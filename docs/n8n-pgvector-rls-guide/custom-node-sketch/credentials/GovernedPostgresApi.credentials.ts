import type { ICredentialType, INodeProperties } from 'n8n-workflow';

/**
 * Credential type used ONLY by the Governed Knowledge node.
 * The standard Postgres and PGVector nodes ask for the "postgres" credential
 * type, so they cannot use this one.
 */
export class GovernedPostgresApi implements ICredentialType {
	name = 'governedPostgresApi';

	displayName = 'Governed Postgres (knowledge base)';

	properties: INodeProperties[] = [
		{ displayName: 'Host', name: 'host', type: 'string', default: '' },
		{ displayName: 'Port', name: 'port', type: 'number', default: 5432 },
		{ displayName: 'Database', name: 'database', type: 'string', default: '' },
		{ displayName: 'User', name: 'user', type: 'string', default: '' },
		{
			displayName: 'Password',
			name: 'password',
			type: 'string',
			typeOptions: { password: true },
			default: '',
		},
		{
			displayName: 'CA Certificate (PEM)',
			name: 'ca',
			type: 'string',
			typeOptions: { rows: 4 },
			default: '',
			description: 'CA that signed the database certificate. Verification is always on.',
		},
		{ displayName: 'Identity Provider Issuer', name: 'issuer', type: 'string', default: '' },
		{ displayName: 'Identity Provider JWKS URL', name: 'jwksUrl', type: 'string', default: '' },
		{ displayName: 'Token Audience', name: 'audience', type: 'string', default: '' },
		{
			displayName: 'Embeddings URL (OpenAI-compatible)',
			name: 'embeddingsUrl',
			type: 'string',
			default: '',
			placeholder: 'https://<llm-gateway>/v1/embeddings',
		},
		{ displayName: 'Embeddings Model', name: 'embeddingsModel', type: 'string', default: '' },
		{
			displayName: 'Embeddings API Key',
			name: 'embeddingsApiKey',
			type: 'string',
			typeOptions: { password: true },
			default: '',
		},
	];
}
