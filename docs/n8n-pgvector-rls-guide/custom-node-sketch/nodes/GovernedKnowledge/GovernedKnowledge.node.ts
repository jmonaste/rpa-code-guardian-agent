import type {
	IDataObject,
	IExecuteFunctions,
	INodeExecutionData,
	INodeType,
	INodeTypeDescription,
} from 'n8n-workflow';
import { NodeConnectionTypes, NodeOperationError } from 'n8n-workflow';
import { Client } from 'pg';
import { createRemoteJWKSet, jwtVerify } from 'jose';

/**
 * Governed Knowledge: search and load pgvector data as the VERIFIED user.
 * - Only fixed operations; no free SQL.
 * - The user identity comes from a signed ID token (verified here), never from a typed field.
 * - The database role behind the credential can only EXECUTE kb.search / kb.ingest.
 * Sketch for discussion: compiles against n8n-workflow, not production-hardened.
 */
export class GovernedKnowledge implements INodeType {
	description: INodeTypeDescription = {
		displayName: 'Governed Knowledge',
		name: 'governedKnowledge',
		icon: 'file:governedKnowledge.svg',
		group: ['transform'],
		version: 1,
		subtitle: '={{$parameter["operation"]}}',
		description: 'Search and load governed pgvector data as the verified user',
		defaults: { name: 'Governed Knowledge' },
		inputs: [NodeConnectionTypes.Main],
		outputs: [NodeConnectionTypes.Main],
		usableAsTool: true,
		credentials: [{ name: 'governedPostgresApi', required: true }],
		properties: [
			{
				displayName: 'Operation',
				name: 'operation',
				type: 'options',
				noDataExpression: true,
				options: [
					{ name: 'Search', value: 'search', action: 'Search governed knowledge' },
					{ name: 'Ingest', value: 'ingest', action: 'Load a text chunk into a dataset' },
				],
				default: 'search',
			},
			{
				displayName: 'User Token',
				name: 'userToken',
				type: 'string',
				typeOptions: { password: true },
				default: '',
				required: true,
				description: 'Signed ID token received by the SSO-protected trigger',
			},
			{
				displayName: 'Text',
				name: 'text',
				type: 'string',
				default: '',
				required: true,
				description: 'Question to search for, or chunk to load',
			},
			{
				displayName: 'Top K',
				name: 'k',
				type: 'number',
				typeOptions: { minValue: 1, maxValue: 20 },
				default: 5,
				displayOptions: { show: { operation: ['search'] } },
			},
			{
				displayName: 'Dataset ID',
				name: 'datasetId',
				type: 'string',
				default: '',
				required: true,
				displayOptions: { show: { operation: ['ingest'] } },
			},
		],
	};

	async execute(this: IExecuteFunctions): Promise<INodeExecutionData[][]> {
		const creds = await this.getCredentials('governedPostgresApi');
		const jwks = createRemoteJWKSet(new URL(creds.jwksUrl as string));

		const embed = async (input: string): Promise<string> => {
			const res = (await this.helpers.httpRequest({
				method: 'POST',
				url: creds.embeddingsUrl as string,
				headers: { Authorization: `Bearer ${creds.embeddingsApiKey as string}` },
				body: { model: creds.embeddingsModel, input },
				json: true,
			})) as { data: Array<{ embedding: number[] }> };
			return JSON.stringify(res.data[0].embedding);
		};

		const client = new Client({
			host: creds.host as string,
			port: creds.port as number,
			database: creds.database as string,
			user: creds.user as string,
			password: creds.password as string,
			ssl: { ca: creds.ca as string, rejectUnauthorized: true },
			statement_timeout: 15000,
		});
		await client.connect();

		const out: INodeExecutionData[] = [];
		try {
			const items = this.getInputData();
			for (let i = 0; i < items.length; i++) {
				// 1. Verify who is asking: signature, issuer, audience and expiry.
				const token = this.getNodeParameter('userToken', i) as string;
				let user: string;
				try {
					const { payload } = await jwtVerify(token, jwks, {
						issuer: creds.issuer as string,
						audience: creds.audience as string,
					});
					user = String(payload.sub ?? '');
				} catch (error) {
					throw new NodeOperationError(this.getNode(), 'Invalid or expired user token', {
						itemIndex: i,
					});
				}
				if (!user) {
					throw new NodeOperationError(this.getNode(), 'Token has no subject', { itemIndex: i });
				}

				// 2. Run one fixed, parameterised call. The function sets the identity
				//    for this transaction only (set_config(..., true)).
				const operation = this.getNodeParameter('operation', i) as string;
				const text = this.getNodeParameter('text', i) as string;
				const embedding = await embed(text);

				if (operation === 'search') {
					const k = this.getNodeParameter('k', i) as number;
					const res = await client.query(
						'SELECT text, metadata, distance FROM kb.search($1, $2::vector, $3)',
						[user, embedding, k],
					);
					for (const row of res.rows as IDataObject[]) {
						out.push({ json: row, pairedItem: { item: i } });
					}
				} else {
					const datasetId = this.getNodeParameter('datasetId', i) as string;
					await client.query('SELECT kb.ingest($1, $2::uuid, $3, $4::vector)', [
						user,
						datasetId,
						text,
						embedding,
					]);
					out.push({ json: { loaded: true, datasetId }, pairedItem: { item: i } });
				}
			}
		} finally {
			await client.end();
		}
		return [out];
	}
}
