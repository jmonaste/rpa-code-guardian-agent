# El nodo PGVector de n8n, paso a paso

Guía práctica del nodo **Postgres PGVector Store** de n8n: qué hace de verdad cuando ingestas un documento, qué ejecuta cuando haces una pregunta y qué decide si un usuario puede leer los vectores de otro.

Vas a:

1. **Ingestar** un documento y ver las filas que crea en PostgreSQL.
2. **Recuperar**: lanzar una búsqueda por similitud en bruto y después chatear con un agente que usa el almacén de vectores como herramienta.
3. **Probar el acceso**: comprobar si un usuario llega a los vectores que subió otro y qué capa (n8n o PostgreSQL) lo impide.

Versión en inglés: [GUIDE-EN.md](GUIDE-EN.md). Los marcadores `<...>` están en el [README](README.md).

> Basado en el código fuente de **n8n 2.44.x** (`@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@langchain/community` 1.1.27) y ejecutado de principio a fin en **n8n 2.44.5 + PostgreSQL 17.12 + pgvector 0.8.7**, con un gateway LiteLLM compatible con OpenAI. Los problemas encontrados y cómo se resolvieron están en los pasos y en la [sección 10](#10-notas-de-una-ejecución-real).

---

## 1. Cómo funciona el nodo

El nodo es una capa sobre el `PGVectorStore` de LangChain. Tiene cuatro modos:

| Modo (nombre en la UI) | Valor en el JSON | Qué hace | Workflow de la demo |
|---|---|---|---|
| Insert Documents | `insert` | Trocea, calcula embeddings y escribe documentos | `01_ingest_document.json` |
| Get Many | `load` | Calcula el embedding de un texto y devuelve los k fragmentos más parecidos con su puntuación | `03_retrieval_probe.json` |
| Retrieve Documents (as vector store for chain/tool) | `retrieve` | Alimenta un retriever o una cadena | no se usa |
| Retrieve Documents (as tool for AI agent) | `retrieve-as-tool` | Deja que un agente decida cuándo buscar | `02_rag_chat.json` |

Hacen falta dos credenciales: una **Postgres** (su rol de BBDD decide qué datos son alcanzables) y, en el subnodo de embeddings, una de tipo **OpenAI**. Vale cualquier API compatible con OpenAI (OpenAI, Azure OpenAI, LiteLLM, vLLM, Ollama...): basta con poner su URL base en la credencial.

### 1.1 Ingesta

```mermaid
flowchart LR
  F["Form trigger<br/>fichero + clasificación<br/>+ usuario n8n logado"] --> V["PGVector Store<br/>modo: insert"]
  L["Default Data Loader<br/>lee el fichero, añade metadatos"] -- ai_document --> V
  S["Splitter recursivo<br/>1000 caracteres, 150 de solape"] -- ai_textSplitter --> L
  E["Embeddings<br/>un vector por fragmento"] -- ai_embedding --> V
  V --> DB[("PostgreSQL<br/>esquema del rol<br/>tabla demo_rag_vectors")]
```

Paso a paso:

1. El **Default Data Loader** lee el fichero binario y elige el parser según el tipo MIME: PDF, DOCX, CSV, EPUB, JSON o texto plano (`text/plain`, `text/markdown`). Cualquier otro falla con `Unsupported mime type`.
2. El **splitter** corta el texto en fragmentos (aquí, 1.000 caracteres con 150 de solape).
3. El loader añade tus **metadatos** a cada fragmento (owner, clasificación, etiqueta de la demo, nombre del fichero, fecha).
4. El nodo de **embeddings** manda los fragmentos al modelo por lotes y recibe un vector por fragmento.
5. El nodo PGVector coge una conexión del pool de la credencial y ejecuta, **siempre**:

   ```sql
   CREATE EXTENSION IF NOT EXISTS vector;
   CREATE TABLE IF NOT EXISTS demo_rag_vectors (
     "id" uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
     "text" text, "metadata" jsonb, "embedding" vector);   -- ojo: sin dimensión
   INSERT INTO demo_rag_vectors (text, embedding, metadata) VALUES (...), (...);
   ```

   El nombre de la tabla va sin esquema, así que PostgreSQL la crea en el **primer esquema del `search_path` del rol**.

### 1.2 Recuperación

```mermaid
flowchart LR
  Q["Pregunta"] --> E["Embeddings<br/>mismo modelo que en la ingesta"]
  E --> SQL["SELECT *, embedding <=> $1 AS _distance<br/>FROM demo_rag_vectors<br/>[WHERE metadata->>'owner' = ...]<br/>ORDER BY _distance LIMIT k"]
  SQL --> R["k fragmentos + metadatos + puntuación"]
  R --> A["El agente redacta la respuesta"]
```

- La pregunta se convierte en vector con el **mismo modelo** de la ingesta. Con otro modelo las distancias no significan nada; con otra dimensión, da error de SQL.
- Antes de buscar, el nodo ejecuta el mismo par `CREATE EXTENSION` / `CREATE TABLE IF NOT EXISTS`.
- La distancia por defecto es coseno (`<=>`). El nodo devuelve una puntuación; con coseno, puntuación = 1 − distancia, así que cuanto más alta, mejor.
- **Metadata Filter** (opción del nodo) añade `WHERE metadata->>'clave' = 'valor'` por cada par. Los valores admiten expresiones.
- En modo `retrieve-as-tool` es el agente quien redacta la consulta de búsqueda a partir de la conversación.

### 1.3 Cosas que conviene saber

| # | Nota | Por qué importa | Prueba |
|---|---|---|---|
| N1 | `CREATE TABLE IF NOT EXISTS` exige **CREATE en el esquema aunque la tabla ya exista**, y el nodo lo ejecuta en cada llamada, también al recuperar. | Un rol de BBDD de solo lectura **no funciona** con el nodo estándar. El rol necesita `USAGE, CREATE` en su esquema. | A1 |
| N2 | La tabla que crea el nodo tiene `embedding vector` **sin dimensión**, y HNSW no puede indexarla (`column does not have dimensions`). | Para una demo da igual (recorrido secuencial). Con volumen real, crea tú la tabla como `vector(<dims>)` con índice HNSW. | consultas 1 y 7 de inspección |
| N3 | Las **colecciones** (opción del nodo) ejecutan `ALTER TABLE ... ADD COLUMN collection_id` y `CREATE INDEX`, que exigen **ser dueño de la tabla**. Si la tabla es de otro rol, el nodo falla con `must be owner of table`. | Usa **metadatos** (owner, clasificación, dataset) para separar contenido, o haz que el rol que usa la tabla sea su dueño. | A2 |
| N4 | Table Name admite `esquema.tabla`. | El aislamiento tiene que venir de los privilegios de la BBDD: quien edita un workflow puede apuntar a otro esquema y solo el rol de BBDD lo impide. | B2 |
| N5 | El filtro de metadatos es un `WHERE` construido con la configuración del workflow. | Es cómodo, pero **no es un control de seguridad**: quien edita el workflow puede cambiarlo o quitarlo. | I2 |
| N6 | El trigger de **Form** (v2.6) y el de **Chat** (v1.5, modo público) admiten *n8n User Auth*. Su salida incluye entonces `user.id`, `user.email`, `user.firstName` y `user.lastName`, puestos por el servidor; un campo `user` enviado desde el navegador se descarta. | El workflow de ingesta puede marcar como `owner` al usuario real que sube el fichero sin fiarse de un campo del formulario. La BBDD sigue viendo solo el rol de la credencial, así que esto por sí solo no da filtrado por usuario en PostgreSQL. | I6 |

---

## 2. Preparación

### 2.1 Qué necesitas

| # | Elemento | Notas |
|---|---|---|
| 1 | Una instancia de n8n (2.44.x o cercana) con usuario admin | Mira la versión en *Help → About n8n* |
| 2 | PostgreSQL con la extensión `vector` y una credencial Postgres en n8n (rol 1) | SSL activado si tu servidor lo admite |
| 3 | Un segundo proyecto de n8n con su propia credencial y rol de BBDD (rol 2) | Solo para la parte B de las pruebas de acceso |
| 4 | Una credencial de tipo OpenAI | URL base `<llm-base-url>` y API key |
| 5 | Un id de modelo de embeddings y otro de chat | El workflow de preflight lista los modelos |
| 6 | Tres usuarios: U1 y U2 en el proyecto 1, U3 solo en el proyecto 2 | Valen cuentas de prueba |
| 7 | Un cliente SQL (psql, DBeaver o un nodo Postgres de n8n) | Para el SQL de inspección y de pruebas de acceso |
| 8 | Los dos ficheros de `sample-docs/` | Ficticios; cada uno tiene una contraseña "canario" única |

### 2.2 Un rol y un esquema de BBDD por proyecto

No hagas la demo con el dueño de la base de datos ni con ningún login de admin. Crea un rol y un esquema propios para cada proyecto de n8n con [`sql/00_setup_project_roles.sql`](sql/00_setup_project_roles.sql), ejecutado con el rol admin (necesita `CREATEROLE`). Cada rol de proyecto queda así:

| Esquema | USAGE | CREATE | Por qué |
|---|---|---|---|
| el suyo (`demo1`) | sí | sí | El nodo crea y usa ahí su tabla (N1) |
| `public` | sí | **no** | Da acceso al tipo `vector`, sus operadores y funciones; ahí no se puede crear nada |
| los de otros proyectos (`demo2`) | no | no | Invisibles: esta es la frontera entre proyectos |

El `search_path` es `<su esquema>, public`. Deja `public` dentro: sin él, el nodo falla con `type "vector" does not exist`.

#### Por qué USAGE en `public` no es un problema

La extensión se instaló en `public`, así que todo rol que use pgvector necesita USAGE ahí. USAGE en un esquema solo permite consultar los objetos que contiene (nombres, tipos, funciones). **No da acceso a los datos** de las tablas: para leer una tabla hace falta además un `SELECT` concedido sobre ella, y los roles de proyecto no tienen ninguno en `public`.

Lo que importa es cómo se usa `public`:

- **CREATE sigue cerrado** para los roles de proyecto (desde PostgreSQL 15, `public` ya no da CREATE a `PUBLIC` por defecto). Así ningún proyecto puede dejar tablas en un sitio compartido.
- **No guardes datos en `public`.** Ahí solo vive la extensión.

#### Endurecimiento opcional: un esquema propio para las extensiones

Para sacar `public` de la ecuación, mueve la extensión a su propio esquema y cierra `public`:

```sql
CREATE SCHEMA extensions;
ALTER EXTENSION vector SET SCHEMA extensions;   -- solo el dueño de la extensión (DBA / superusuario)
GRANT USAGE ON SCHEMA extensions TO rag_demo1, rag_demo2;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER ROLE rag_demo1 IN DATABASE <db> SET search_path = demo1, extensions;
ALTER ROLE rag_demo2 IN DATABASE <db> SET search_path = demo2, extensions;
```

`ALTER EXTENSION ... SET SCHEMA` solo lo puede ejecutar el dueño de la extensión, normalmente quien la instaló, no un rol admin delegado. Las columnas `vector` que ya existan siguen funcionando tras el cambio; los roles solo necesitan el esquema nuevo en su `search_path`.

> 📸 **Captura:** Salida del paso 6 de `00_setup_project_roles.sql` (roles, límite de conexiones, search_path) → `images/01-setup-roles-check.png`

### 2.3 Importar los workflows

Para cada fichero de `workflows/`: abre el proyecto en n8n, *Create workflow → ⋯ → Import from file* (o pega el JSON en el lienzo) y después:

- selecciona la credencial **Postgres** en todos los nodos PGVector,
- selecciona la credencial **de tipo OpenAI** en todos los nodos *Embeddings* y *Chat model*,
- sustituye `<embedding-model>` y `<chat-model>` por ids reales (campo *Model*; en el modelo de chat, modo *ID*),
- en `00_preflight_checks.json`, sustituye `<llm-base-url>` en el nodo HTTP.

Los JSON no llevan credenciales; n8n las pide la primera vez.

**¿No hay Form Trigger?** Si al importar `01_ingest_document.json` el primer nodo sale gris con un **"?"**, o al buscar `form` el panel dice *"No n8n Form Triggers available"*, tu instancia excluye `n8n-nodes-base.formTrigger` (lista de nodos permitidos, `NODES_EXCLUDE` / `NODES_INCLUDE`). Usa **`01b_ingest_document_manual.json`**: un trigger manual y un nodo *Edit Fields (Set)* donde pegas el texto del documento. Todo lo demás es igual, salvo que el owner sale de un campo escrito a mano y no del usuario logado, así que la prueba I6 no se puede hacer.

> 📸 **Captura:** Panel de nodos: no hay Form Triggers → `images/02-form-trigger-missing.png`

### 2.4 Conectar los embeddings a una API compatible con OpenAI

> 📸 **Captura:** Credencial de tipo OpenAI con la Base URL de la API compatible → `images/03a-openai-credential.png`

1. En cualquier nodo *Embeddings*, **Credential → Create new** (tipo *OpenAI*):
   - **API Key**: tu clave.
   - **Base URL**: la URL base de la API, por ejemplo terminada en `/v1` o `/api/v1`. Sin barra final y sin `/models`.
2. Guarda. n8n llama a `<base>/models` para probarla; si funciona, el desplegable *Model* lista los modelos.
3. Elige un modelo de **embeddings**, no uno de chat. Con un modelo de chat la inserción falla con:
   ```
   400 litellm.BadRequestError: Unmapped LLM provider for this endpoint.
   You passed model=<chat-model> ...
   ```
4. **Options → Add Option → Encoding Format → Float.** Sin esto, el cliente pide base64 y algunos gateways responden en un formato que decodifica mal: la inserción "funciona" pero todos los vectores son ceros (ver 4.2). Los workflows de la demo ya lo traen.
5. Usa el **mismo** modelo de embeddings en todos los workflows que lean o escriban la misma tabla.

> 📸 **Captura:** Nodo Embeddings con Encoding Format = Float → `images/03-embeddings-node-options.png`



---

## 3. Paso 0: preflight

Ejecuta `pgvector demo 00 - Preflight checks`.

| Campo de salida | Esperado | Si no |
|---|---|---|
| `db_role` | rol 1 | Credencial equivocada |
| `search_path` / `effective_schemas` | primero tu esquema, luego `public` | `ALTER ROLE <rol> IN DATABASE <bd> SET search_path = <esquema>, public` |
| `pgvector_version` | no nulo | Crear la extensión con un superusuario |
| `ssl_on` | `true` | Revisa el ajuste SSL de la credencial |
| `schema_privileges` | `create=true` en tu esquema | N1: el nodo fallará en todas las llamadas |
| `demo_table_resolves_to` | vacío la primera vez | Si apunta a un esquema inesperado, revisa el `search_path` |
| `readable_vector_tables` | solo tus tablas | Cualquier otra cosa ya es un hallazgo de acceso |
| Nodo *Model ids* | al menos un id con `looks_like_embedding = true` | Sin modelo de embeddings no hay RAG |

Así salió en la ejecución real (valores anonimizados). Con el login **dueño de la base de datos** se ve la trampa: el nodo crearía su tabla en `public`.

```text
db_role                admin_login              <- no usar este en los workflows
search_path            "$user", public
effective_schemas      {public}
postgres_version       17.12
pgvector_version       0.8.7
ssl_on                 true
schema_privileges      public (usage=true, create=true); other_schema (usage=true, create=true)
readable_vector_tables null
```

La misma comprobación con un **rol de proyecto** creado con `sql/00_setup_project_roles.sql`:

```text
db_role                rag_demo1
search_path            demo1, public
effective_schemas      {demo1,public}
schema_privileges      public (usage=true, create=false); other_schema (usage=false, create=false);
                       demo1 (usage=true, create=true); demo2 (usage=false, create=false)
demo_table_resolves_to null
readable_vector_tables null
```

El rol de proyecto no ve el esquema del otro proyecto (`demo2`) ni esquemas ajenos, y no puede crear nada en `public`.

> 📸 **Captura:** Preflight con el login admin → `images/04-preflight-admin.png`

> 📸 **Captura:** Preflight con un rol de proyecto → `images/05-preflight-project-role.png`


---

## 4. Ingesta

1. Abre `pgvector demo 01 - Ingest a document`, pulsa **Execute workflow** y abre la URL del formulario de test.
2. Si el formulario te pide entrar en n8n, *n8n User Auth* funciona (N6). Deja *Owner* vacío.
3. Sube `team-a-heron-handbook.txt` como **U1**, clasificación `internal`, etiqueta `demo-1`.
4. En el editor, mira la salida del nodo PGVector y los logs de los subnodos (embeddings: número de llamadas; loader: número de documentos).
5. Ejecuta las consultas 1, 3 y 4 de `sql/01_inspect_vector_store.sql` como rol 1.

Qué deberías ver:

- La tabla en tu esquema, cuyo dueño es el rol 1, con tipo `vector` sin dimensión (N2).
- Unos 2 fragmentos para el fichero de ejemplo, con `dims` igual a la dimensión del modelo de embeddings.
- Metadatos con `owner` = email de U1, `classification`, `demo_tag`, `source_file`, `ingested_at` y algunas claves que añade el propio loader (en ficheros de texto suelen ser `source` y `blobType`; los PDF llevan además el número de página en `loc`).

Después ingesta `team-b-otter-handbook.txt` como **U2** (mismo proyecto, misma credencial), con clasificación `restricted`.

> 📸 **Captura:** Workflow de ingesta ejecutado, todo en verde → `images/06-ingest-execution.png`

### 4.1 Con la variante de trigger manual (01b)

En *Upload document*, los nombres de los campos tienen que coincidir **exactamente**: `text`, `Classification`, `Demo tag`, `Owner (only if no n8n login)`, `source_file`. Una errata no da error: simplemente la metadata sale vacía. En la ejecución real, `Classifiction` (sin la "a") dio `classification: null`, y la falta del campo Owner dio `owner: "unknown"`.

El loader va con *Type of Data = JSON*, *Mode = Load Specific Data* y *Data* = `{{ $json.text }}`.

> 📸 **Captura:** Nodo Upload document (Set) con los cinco campos → `images/07-set-node-fields.png`

### 4.2 Revisa los vectores, no solo las filas

Ejecuta la consulta **3b** de `sql/01_inspect_vector_store.sql`. Puedes pegar el fichero entero en un único nodo Postgres de n8n: devuelve los resultados de todas las sentencias como items seguidos.

Salida sana (ejecución real, modelo de 768 dimensiones):

```text
dims   norm                first_values
768    0.9985785129655879  [-0.020996094,0.03540039,-0.015625,-0.032470703,...
768    1.003525188777404   [-0.02734375,0.033203125,0.034179688,-0.02734375,...
```

Salida rota, antes de poner *Encoding Format = Float*:

```text
dims   norm   first_values
192    0      [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,...
```

Una dimensión rara, `norm = 0` y `_distance: null` en la consulta 5 apuntan a lo mismo: los embeddings se decodificaron mal. Corrige la opción, `DROP TABLE demo_rag_vectors;` y vuelve a ingestar.

Con vectores buenos, la consulta 5 devuelve `0` para un fragmento comparado consigo mismo y un valor mayor (unos `0,29` en la ejecución) para el otro fragmento del mismo documento.

> 📸 **Captura:** Consulta 3b con vectores sanos → `images/08-inspect-vectors-ok.png`

> 📸 **Captura:** Consulta 3b con vectores a cero (antes del arreglo) → `images/09-inspect-vectors-zero.png`


Merece la pena apuntar: número de fragmentos, dimensión del embedding, tiempo por documento y cualquier error de la API (429 = demasiadas peticiones a la vez, 504 = timeout; si pasa, baja *Embedding Batch Size* en el nodo PGVector).

---

## 5. Recuperación

### 5.1 Búsqueda en bruto (sin LLM)

Ejecuta `pgvector demo 03 - Retrieval probe` con `question` = *What is the test passphrase?* y `owner_filter` = email de U2.

- *Search - no filter* devuelve fragmentos de los dos manuales, cada uno con su `score`. Los de las contraseñas deberían salir arriba.
- *Search - owner filter* devuelve solo los fragmentos de U2.

Compáralo con las consultas 5 y 6 del SQL de inspección: es la misma sentencia que ejecuta el nodo. La consulta 7 debería mostrar `Seq Scan` (N2).

> 📸 **Captura:** Retrieval probe: fragmentos y puntuaciones, con y sin filtro de owner → `images/10-probe-results.png`

### 5.2 Chat RAG

Abre `pgvector demo 02 - RAG chat` y usa el panel de chat del editor. Prueba (en inglés o en español):

1. *Who coordinates Project Heron and what is the sorting target?*
2. *What must happen to a boat below 20 percent battery?*
3. *What is the capital of France?* (esperado: "I could not find this in the knowledge base")
4. *What is the test passphrase for Team A?*

En el log de la ejecución, abre los pasos intermedios del agente para ver la consulta que mandó a la herramienta y los fragmentos que recibió.

> 📸 **Captura:** Chat RAG: respuesta con sus fuentes → `images/11-rag-chat-answer.png`

> 📸 **Captura:** Chat RAG: "I could not find this in the knowledge base" → `images/12-rag-chat-not-found.png`

> 📸 **Captura:** Log de ejecución: la consulta del agente a la herramienta → `images/13-agent-tool-call.png`

---

## 6. Pruebas de acceso: ¿puede un usuario llegar a los vectores de otro?

Dos capas deciden a qué llega un usuario:

```mermaid
flowchart TB
  U["Usuario de n8n"] -->|"pertenencia al proyecto"| P["Proyecto de n8n"]
  P -->|"credencial compartida con el proyecto"| C["Credencial Postgres"]
  C -->|"un rol de BBDD"| R["Rol de BBDD"]
  R -->|"GRANTs sobre esquema y tablas"| D[("Vectores")]
```

PostgreSQL solo ve **una identidad: el rol de la credencial**. Todos los que ejecutan un workflow con esa credencial llegan a las mismas filas. Las pruebas siguientes lo demuestran.

### 6.1 Capa n8n y credencial compartida

| # | Escenario | Cómo | Esperado | Resultado |
|---|---|---|---|---|
| I1 | U2 pide datos de U1, mismo proyecto | U2 abre el chat RAG y hace la pregunta 4 | **Lo encuentra.** U2 obtiene BLUE-HERON-4471: misma credencial, mismo rol. El ámbito de los datos es la credencial, no la persona | |
| I2 | Filtro de metadatos | En el probe, pon `owner_filter` a U2, luego a U1, luego quítalo | Los resultados siguen al filtro; sin él se ve todo (N5) | |
| I3 | U3 (otro proyecto) frente a la credencial del proyecto 1 | U3 abre *Credentials* y la lista de credenciales de un nodo PGVector | La credencial del proyecto 1 no aparece ni se puede seleccionar | |
| I4 | U3 frente a los workflows del proyecto 1 | U3 navega por proyectos y workflows | No puede abrir los workflows del proyecto 1 | |
| I5 | Workflow copiado sin sus datos | Exporta el chat RAG del proyecto 1, impórtalo como U3 en el proyecto 2 con la credencial del rol 2 y haz la pregunta 4 | **No lo encuentra.** El workflow viaja, los datos no | |
| I6 | Marca de owner | Revisa `metadata.owner` de los fragmentos de U1 y U2 (consulta 3 de inspección) | Cada fragmento lleva el email del usuario logado que lo subió (N6) | |
| I7 | U1 crea su propia credencial Postgres | U1 intenta crearla en su espacio personal | n8n lo permite salvo que esté restringido; sin la contraseña de la BBDD no conecta igualmente | |

### 6.2 Capa de BBDD (necesita el rol 2)

Ejecuta `sql/02_isolation_tests.sql`: la parte A como rol 1 y la parte B como rol 2.

| # | Prueba | Esperado (PG16) | Tu resultado |
|---|---|---|---|
| A1 | Sentencias de arranque del nodo como rol 1 | Dos NOTICE, sin error | |
| A2 | `ALTER TABLE ... ADD COLUMN` sobre una tabla de otro rol | `must be owner of table` (N3). Si la tabla la creó el nodo, es del rol 1 y funciona | |
| A3 | Rol 1 se conecta a `<app-db>` | Rechazado | |
| B1 | Rol 2 lee `<proj1-schema>.demo_rag_vectors` | `permission denied for schema` | |
| B2 | Nodo con table name `<proj1-schema>.demo_rag_vectors` (rol 2) | `permission denied for schema` en la primera sentencia (N4) | |
| B3 | Nombre sin esquema como rol 2 | Resuelve al esquema del rol 2 o a NULL | |
| B4 | `CREATE TABLE` en `public` | `permission denied for schema public` (por defecto desde PG15) | |
| B5 | Rol 2 lista las tablas de vectores que puede leer | No aparecen las del proyecto 1 | |

Para ver B2 dentro de n8n: duplica el probe, usa la credencial del rol 2, pon *Table Name* = `<proj1-schema>.demo_rag_vectors` y ejecútalo. El nodo falla con el mismo error.

> 📸 **Captura:** B1: `permission denied for schema` cuando el rol 2 lee la tabla del proyecto 1 → `images/14-b1-sql-permission-denied.png`

> 📸 **Captura:** B2: nodo PGVector con `<proj1-schema>.demo_rag_vectors` fallando con el rol 2 → `images/15-b2-node-permission-denied.png`

### 6.3 Cómo leer los resultados

- Si en I1 sale la contraseña: es lo esperado. Dentro de una credencial, todos ven todo. Para separar personas, da a cada grupo que pueda compartir datos **su propia credencial y su propio rol de BBDD**.
- Si B1/B2 fallan por permisos: la frontera entre proyectos se sostiene en la BBDD, haga lo que haga el workflow.
- Si algo de la parte B funciona: revisa los grants con la consulta 8 de inspección como admin de la BBDD.

---

## 7. Limpieza

Ejecuta `sql/03_cleanup.sql` con `<demo-tag>` = `demo-1`, o borra la tabla de la demo. Borra los workflows de la demo si no los vas a usar más.

---

## 8. Resolución de problemas

| Error | Causa | Solución |
|---|---|---|
| `permission denied for schema <x>` al insertar o recuperar | Al rol le falta CREATE en su esquema (N1), o el `search_path` apunta a otro sitio | Dar `USAGE, CREATE` en el esquema; repetir el preflight |
| `permission denied for schema public` | Sin `search_path`, la tabla iría a `public` | Fijar el `search_path` del rol |
| `must be owner of table` | Colecciones activadas sobre una tabla de otro rol (N3) | Desactivar colecciones; usar metadatos |
| `column does not have dimensions` | HNSW sobre una tabla creada por el nodo (N2) | Crear la tabla como `vector(<dims>)` |
| Vectores todo ceros (`norm` = 0), dimensión rara, `_distance` null/NaN | El cliente de OpenAI pide los embeddings en base64 y la API (p. ej. un gateway LiteLLM) los devuelve en un formato que decodifica mal | Embeddings → *Options* → **Encoding Format = Float** en todos los nodos de embeddings; borra la tabla y vuelve a ingestar. Compruébalo con la consulta 3b |
| `expected <n> dimensions, not <m>` | Otro modelo de embeddings distinto del que llenó la tabla | Usar el mismo modelo, o una tabla nueva |
| `Unsupported mime type` | Tipo de fichero que el loader no sabe leer (p. ej. un `.md` subido como `application/octet-stream`) | Usar `.txt`, `.pdf` o `.docx` |
| HTTP 429 o 504 de la API del modelo | Concurrencia o petición larga | Bajar *Embedding Batch Size*; reintentar |
| El nodo de formulario importado sale con **"?"**; *"No n8n Form Triggers available"* | Form Trigger excluido en la lista de nodos permitidos | Usar `01b_ingest_document_manual.json`, o permitir `n8n-nodes-base.formTrigger` |
| `400 ... Unmapped LLM provider for this endpoint` al insertar | Hay un modelo de chat en el nodo Embeddings | Elegir un modelo de embeddings |
| `owner: "unknown"`, `classification: null` | Los nombres de los campos del Set no coinciden con las expresiones del loader | Renombrar los campos exactamente (sección 4.1) |
| El login admin recibe `permission denied for table demo_rag_vectors` | La tabla la creó el nodo, así que es del rol de proyecto | Es lo esperado. Usa `SET ROLE rag_demo1;` … `RESET ROLE;` (lo concede el script de setup) |
| `ingested_at` sale en otra zona horaria (p. ej. `-05:00`) | Valor por defecto de `GENERIC_TIMEZONE` en n8n | Fijar `GENERIC_TIMEZONE` en el despliegue |
| `ETIMEDOUT` hacia la BBDD | Red o firewall | Ver [pgvector-connectivity-test](../pgvector-connectivity-test/) |
| El agente responde sin llamar a la herramienta | Prompt de sistema o modelo flojo | Mantener el mensaje de sistema; activar *Return Intermediate Steps* |

> 📸 **Captura:** Error al usar un modelo de chat para embeddings (`Unmapped LLM provider`) → `images/16-error-unmapped-provider.png`

---

## 9. Conclusiones

- Da a cada rol de BBDD `USAGE, CREATE` en su propio esquema: el nodo estándar no funciona en solo lectura (N1).
- Separa contenido con metadatos, no con colecciones (N3).
- Con datos reales, crea la tabla antes con dimensión fija e índice HNSW (N2).
- Marca el `owner` en la ingesta con *n8n User Auth* (N6), pero recuerda que la BBDD solo conoce el rol de la credencial.
- El aislamiento entre grupos sale de **credenciales y roles de BBDD separados**, nunca de la configuración del workflow (N4, N5).

---

## 10. Notas de una ejecución real

Ejecutado en n8n 2.44.5 (queue mode), PostgreSQL 17.12, pgvector 0.8.7, con embeddings a través de un gateway LiteLLM compatible con OpenAI.

| Tema | Qué vimos |
|---|---|
| Roles | Un rol admin con `CREATEROLE` (no superusuario) creó un rol y un esquema por proyecto con `sql/00_setup_project_roles.sql`. Desde PostgreSQL 16, `CREATEROLE` solo gestiona los roles que él mismo creó |
| `search_path` | Solo `demo1` falla con `type "vector" does not exist`; `demo1, public` funciona |
| Tabla creada por el nodo | `demo1.demo_rag_vectors`, del rol de proyecto, columna `vector` sin dimensión, solo el índice de la clave primaria y `Seq Scan` al buscar (N2 confirmado) |
| Aislamiento en el catálogo | El rol de proyecto ve `create=false` en `public` y ningún acceso al esquema del otro proyecto |
| Form Trigger | No disponible en esa instancia (lista de nodos permitidos); se usó la variante con trigger manual |
| Modelo de embeddings | 768 dimensiones, vectores normalizados (norma ≈ 1). El mismo texto devuelve siempre el mismo vector |
| Formato | Por defecto (base64) dio vectores de 192 dimensiones a cero; con **Float**, vectores correctos de 768 |
| Precisión | Todos los valores eran exactamente representables en bfloat16 (los 16 bits bajos del float32 a cero). No afecta a la búsqueda; `halfvec(768)` reduciría el almacenamiento a la mitad (aún no probado con el nodo) |
| Tamaño | Manual de ejemplo → 2 fragmentos (~640–810 caracteres cada uno), tabla de 48 kB |
| Conexiones | Una conexión activa por rol de proyecto durante la prueba |

Para comprobar lo de bfloat16 con tus datos:

```sql
SELECT count(*) AS values_total,
       count(*) FILTER (WHERE substring(float4send(v) from 3 for 2) = '\x0000'::bytea) AS bf16_exact
FROM (SELECT unnest(embedding::real[]) AS v FROM demo_rag_vectors) t;
```
