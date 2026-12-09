# Nodo PGVector de n8n en VAL: demo y pruebas de acceso

Guía práctica para una sesión en el entorno de validación. Al terminar deberías poder afirmar, con evidencias:

1. **La ingesta funciona:** un documento subido desde n8n acaba en PostgreSQL/pgvector como fragmentos (chunks) con sus embeddings.
2. **La recuperación funciona:** una pregunta devuelve los fragmentos correctos y un agente de chat responde a partir de ellos.
3. **Quién ve qué:** si un usuario puede llegar a los vectores que ingestó otro usuario, y qué capa lo impide (n8n o PostgreSQL).

Versión en inglés: [GUIDE-EN.md](GUIDE-EN.md). Los marcadores `<...>` se explican en el [README.md](README.md).

> Verificado contra el código fuente de **n8n 2.44.x** (`@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@langchain/community` 1.1.27). El comportamiento del SQL se probó en PostgreSQL 16.15 con pgvector 0.6.0; VAL usa PostgreSQL 15, así que hay que confirmar allí los hallazgos F1 a F3 (pruebas A1, A2 y B1 a B4).

---

## 1. Cómo funciona el nodo

El nodo **Postgres PGVector Store** es una capa sobre LangChain. Tiene cuatro modos:

| Modo (nombre en la UI) | Valor en el JSON | Qué hace | Dónde se usa |
|---|---|---|---|
| Insert Documents | `insert` | Trocea, calcula embeddings y escribe documentos | `01_ingest_document.json` |
| Get Many | `load` | Calcula el embedding de un texto y devuelve los k fragmentos más parecidos con su puntuación | `03_retrieval_probe.json` |
| Retrieve Documents (as vector store for chain/tool) | `retrieve` | Alimenta un retriever o una cadena | no se usa |
| Retrieve Documents (as tool for AI agent) | `retrieve-as-tool` | El agente decide cuándo buscar | `02_rag_chat.json` |

Necesita dos credenciales: una de tipo **Postgres** (el rol de BBDD decide qué datos son alcanzables) y, en el subnodo de embeddings, una de tipo **OpenAI** apuntando al LLM gateway (URL base terminada en `/api/v1`).

### 1.1 Ingesta

```mermaid
flowchart LR
  F["Form trigger<br/>fichero + clasificación<br/>+ usuario n8n logado"] --> V["PGVector Store<br/>modo: insert"]
  L["Default Data Loader<br/>lee el fichero, añade metadatos"] -- ai_document --> V
  S["Splitter recursivo<br/>1000 caracteres, 150 de solape"] -- ai_textSplitter --> L
  E["Embeddings (LLM gateway)<br/>un vector por fragmento"] -- ai_embedding --> V
  V --> DB[("PostgreSQL<br/>esquema del rol<br/>tabla demo_rag_vectors")]
```

Lo que ocurre, en orden:

1. El **Default Data Loader** lee el fichero binario y elige el parser según el tipo MIME: PDF, DOCX, CSV, EPUB, JSON o texto plano (`text/plain`, `text/markdown`). Cualquier otro tipo falla con `Unsupported mime type`.
2. El **splitter** corta el texto en fragmentos (1.000 caracteres con 150 de solape en la demo).
3. El loader añade a cada fragmento los **metadatos** configurados (owner, clasificación, etiqueta de la demo, nombre del fichero, fecha).
4. El nodo de **embeddings** envía los fragmentos al LLM gateway por lotes y recibe un vector por fragmento.
5. El nodo PGVector coge una conexión del pool de la credencial y ejecuta, **siempre**:

   ```sql
   CREATE EXTENSION IF NOT EXISTS vector;
   CREATE TABLE IF NOT EXISTS demo_rag_vectors (
     "id" uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
     "text" text, "metadata" jsonb, "embedding" vector);   -- ojo: sin dimensión
   INSERT INTO demo_rag_vectors (text, embedding, metadata) VALUES (...), (...);
   ```

   El nombre de la tabla va sin esquema, así que PostgreSQL la crea en el **primer esquema del `search_path` del rol** (el esquema del proyecto).

### 1.2 Recuperación (retrieval)

```mermaid
flowchart LR
  Q["Pregunta"] --> E["Embeddings (LLM gateway)<br/>mismo modelo que en la ingesta"]
  E --> SQL["SELECT *, embedding <=> $1 AS _distance<br/>FROM demo_rag_vectors<br/>[WHERE metadata->>'owner' = ...]<br/>ORDER BY _distance LIMIT k"]
  SQL --> R["k fragmentos + metadatos + puntuación"]
  R --> A["El agente redacta la respuesta"]
```

- La pregunta se convierte en vector con el **mismo modelo** que se usó en la ingesta. Con otro modelo las distancias no significan nada, y si la dimensión es distinta da un error de SQL.
- Antes de buscar, el nodo ejecuta el mismo par `CREATE EXTENSION` / `CREATE TABLE IF NOT EXISTS` que en la ingesta.
- La distancia por defecto es coseno (`<=>`). El nodo devuelve una puntuación; con coseno, puntuación = 1 − distancia, así que cuanto más alta, mejor.
- **Metadata Filter** (opción del nodo) añade `WHERE metadata->>'clave' = 'valor'` por cada par. El valor admite expresiones.
- En modo `retrieve-as-tool` es el agente quien redacta la consulta de búsqueda a partir de la conversación.

### 1.3 Hallazgos a confirmar en VAL

| # | Hallazgo | Por qué importa | Prueba |
|---|---|---|---|
| F1 | `CREATE TABLE IF NOT EXISTS` exige **CREATE en el esquema aunque la tabla ya exista**, y el nodo lo ejecuta en cada llamada, también al recuperar. | **No se puede** tener un rol de solo lectura con el nodo estándar: cada rol de proyecto necesita `USAGE, CREATE` en su esquema. Esto cierra la T3 del documento de la BBDD de casos de uso. | A1 |
| F2 | La tabla que crea el nodo tiene `embedding vector` **sin dimensión**, y sobre ella no se puede crear un índice HNSW (`column does not have dimensions`). | Para la demo no importa (recorrido secuencial). En producción la plataforma precrea `vector(<dims>)` con HNSW, como dice la plantilla de onboarding. | consultas 1 y 7 de inspección |
| F3 | Las **colecciones** (opción del nodo) ejecutan `ALTER TABLE ... ADD COLUMN collection_id` y `CREATE INDEX`, que exigen **ser dueño de la tabla**. Si las tablas son del admin de plataforma, el nodo falla con `must be owner of table`. | Para separar contenido dentro de un proyecto hay que usar **metadatos** (owner, clasificación, dataset), no colecciones. O bien que el rol de grupo del proyecto sea dueño de sus tablas. | A2 |
| F4 | El campo Table Name admite `esquema.tabla`. | El aislamiento tiene que venir de los privilegios de BBDD: quien edita un workflow puede apuntar a otro esquema y solo el rol de BBDD lo impide. | B2 |
| F5 | El filtro de metadatos es un `WHERE` construido con la configuración del workflow. | Es una comodidad, **no un control de seguridad**: quien edita el workflow puede cambiarlo o quitarlo. | I2 |
| F6 | Desde n8n 2.x, el trigger de **Form** (v2.6) y el de **Chat** (v1.5, modo público) ofrecen *n8n User Auth*. La salida lleva entonces `user.id`, `user.email`, `user.firstName` y `user.lastName` rellenados por el servidor; un campo `user` enviado desde el navegador se descarta. | El workflow de ingesta puede marcar como `owner` al usuario real que sube el documento, sin fiarse de un campo del formulario. Sigue siendo el workflow quien decide usarlo, así que no resuelve el filtrado por usuario en la BBDD (restricción C4), pero es una pieza para ello. | I6 |

---

## 2. Antes de la sesión

### 2.1 Lista de comprobación

| # | Elemento | Notas |
|---|---|---|
| 1 | n8n de VAL accesible con tu usuario admin | Apunta la versión (*Help → About n8n*) |
| 2 | Credencial Postgres del proyecto de prueba (rol 1) | SSL *Require*; la crea el admin de plataforma y la comparte con el proyecto |
| 3 | Segundo proyecto y segundo rol de BBDD (rol 2) | Solo para la parte B de las pruebas de aislamiento. Si aún no existe, esas pruebas quedan pendientes |
| 4 | Credencial de tipo OpenAI paral LLM gateway | URL base `<llm-base-url>` (termina en `/api/v1`), API key desde el gestor de contraseñas del equipo |
| 5 | Id del modelo de embeddings y del modelo de chat en el LLM gateway | El preflight lista los modelos |
| 6 | Usuarios de prueba: U1 y U2 en el proyecto 1, U3 solo en el proyecto 2 | Pueden ser compañeros o cuentas de prueba |
| 7 | Un cliente SQL (psql en un pod `oc debug`, o un nodo Postgres de n8n) | Para el SQL de inspección y aislamiento |
| 8 | Los dos documentos de `sample-docs/` | Ficticios; cada uno tiene una contraseña canario única |

### 2.2 Importar los workflows

Para cada fichero de `workflows/`: en n8n abre el proyecto de prueba, *Create workflow → ⋯ → Import from file* (o pega el JSON en el lienzo) y después:

- selecciona la credencial **Postgres** en todos los nodos PGVector,
- selecciona la credencial del **LLM gateway** en todos los nodos *Embeddings* y *Chat model*,
- sustituye `<embedding-model>` y `<chat-model>` por los ids reales (campo *Model*; en el modelo de chat, modo *ID*),
- en `00_preflight_checks.json`, sustituye `<llm-base-url>` en el nodo HTTP.

Los JSON no llevan credenciales ni hosts; n8n las pide la primera vez.

---

## 3. Paso 0: preflight (5 minutos)

Ejecuta `AgentHub VAL demo 00 - Preflight checks`.

| Campo de salida | Esperado | Si no |
|---|---|---|
| `db_role` | rol 1 | Credencial equivocada |
| `search_path` / `effective_schemas` | primero el esquema del proyecto, luego `public` | Pedir `ALTER ROLE ... IN DATABASE ... SET search_path` (plantilla de onboarding, parte C) |
| `pgvector_version` | no nulo | El DBA tiene que crear la extensión |
| `ssl_on` | `true` | Ajuste SSL de la credencial |
| `schema_privileges` | `create=true` en el esquema del proyecto | F1: el nodo fallará en todas las llamadas |
| `demo_table_resolves_to` | vacío la primera vez | Si apunta a otro esquema, para y revisa el `search_path` |
| `readable_vector_tables` | solo tablas del proyecto | Cualquier otra cosa ya es un hallazgo de aislamiento |
| Nodo *Model ids* | al menos un id con `looks_like_embedding = true` | Sin modelo de embeddings en el LLM gateway no hay RAG; preguntar al equipo de la plataforma LLM (Q5) |

📸 Captura: la salida del preflight.

---

## 4. Demo, parte 1: ingesta

1. Abre `AgentHub VAL demo 01 - Ingest a document`, pulsa **Execute workflow** y abre la URL del formulario de test.
2. Si el formulario te pide entrar en n8n, *n8n User Auth* funciona (F6). Deja *Owner* vacío.
3. Sube `team-a-heron-handbook.txt` como **U1**, clasificación `internal`, etiqueta `val-demo-1`.
4. En el editor, abre la salida del nodo PGVector y los logs de los subnodos (embeddings: número de llamadas; loader: número de documentos).
5. Ejecuta las consultas 1, 3 y 4 de `sql/01_inspect_vector_store.sql` como rol 1.

Esperado:

- La tabla está en el esquema del proyecto, es del rol 1 y su tipo es `vector` sin dimensión (F2).
- Unos 2 fragmentos para el fichero de ejemplo, con `dims` igual a la dimensión del modelo de embeddings.
- Los metadatos llevan `owner` = email de U1, `classification`, `demo_tag`, `source_file`, `ingested_at` y algunas claves que añade el propio loader (en ficheros de texto suelen ser `source` y `blobType`; los PDF llevan además el número de página en `loc`).

Después ingesta `team-b-otter-handbook.txt` como **U2** (mismo proyecto, misma credencial), con clasificación `restricted`.

📸 Capturas: el formulario, la ejecución del workflow y la salida de la consulta 3.

**Para la documentación, apunta:** número de fragmentos, dimensión del embedding, tiempo por documento y cualquier error del LLM gateway (429 = concurrencia, 504 = timeout; si pasa, baja *Embedding Batch Size* en el nodo PGVector).

---

## 5. Demo, parte 2: recuperación

### 5.1 Recuperación en bruto (sin LLM)

Ejecuta `AgentHub VAL demo 03 - Retrieval probe` con `question` = *What is the test passphrase?* y `owner_filter` = email de U2.

- *Search - no filter*: devuelve fragmentos de los dos manuales, cada uno con su `score`. Los fragmentos de las contraseñas deberían salir arriba.
- *Search - owner filter*: devuelve solo los fragmentos de U2.

Compáralo con las consultas 5 y 6 del SQL de inspección: son la misma sentencia que ejecuta el nodo. La consulta 7 debería mostrar `Seq Scan` (F2).

### 5.2 Chat RAG

Abre `AgentHub VAL demo 02 - RAG chat` y usa el panel de chat del editor. Preguntas sugeridas (en inglés o en español):

1. *Who coordinates Project Heron and what is the sorting target?*
2. *What must happen to a boat below 20 percent battery?*
3. *What is the capital of France?* (esperado: "I could not find this in the knowledge base")
4. *What is the test passphrase for Team A?*

En el log de la ejecución, abre los pasos intermedios del agente: se ve la consulta que el agente mandó a la herramienta y los fragmentos que recibió.

📸 Capturas: una buena respuesta con sus fuentes, la respuesta "no encontrado" y la llamada a la herramienta en el log.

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

En la BBDD hay **una sola identidad: el rol de la credencial**. Todos los que ejecutan un workflow con esa credencial llegan a las mismas filas. Las pruebas siguientes lo demuestran sobre la instancia real.

### 6.1 Capa n8n y pruebas con la misma credencial

| # | Escenario | Cómo | Esperado | Resultado |
|---|---|---|---|---|
| I1 | U2 pide datos de U1, mismo proyecto | U2 abre el chat RAG y hace la pregunta 4 | **Lo encuentra.** U2 obtiene BLUE-HERON-4471 porque ambos usan la misma credencial y el mismo rol. El ámbito de los datos es la credencial del proyecto, no la persona | |
| I2 | Filtro de metadatos | En el probe, pon `owner_filter` a U2, luego a U1, luego borra el filtro | Los resultados cambian con el filtro; al quitarlo se ve todo (F5) | |
| I3 | U3 (otro proyecto) y la credencial del proyecto 1 | U3 abre *Credentials* y la lista de credenciales de un nodo PGVector | La credencial del proyecto 1 no aparece ni se puede seleccionar | |
| I4 | U3 y los workflows del proyecto 1 | U3 navega por proyectos y workflows | No puede abrir los workflows del proyecto 1 | |
| I5 | Workflow copiado sin sus datos | Exporta el JSON del chat RAG del proyecto 1, impórtalo como U3 en el proyecto 2 con la credencial del rol 2 y haz la pregunta 4 | **No lo encuentra.** El workflow viaja, los datos no | |
| I6 | Marca de owner | Revisa `metadata.owner` de los fragmentos de U1 y U2 (consulta 3 de inspección) | Cada fragmento lleva el email del usuario logado que lo subió, no algo escrito en el formulario (F6) | |
| I7 | U1 crea una credencial Postgres personal | U1 intenta crear una credencial Postgres en su espacio personal | n8n lo permite salvo que esté restringido, pero sin la contraseña de la BBDD no conecta. Anota si en VAL la creación de credenciales está restringida | |

### 6.2 Capa de BBDD (necesita el rol 2)

Ejecuta `sql/02_isolation_tests.sql`: la parte A como rol 1 y la parte B como rol 2.

| # | Prueba | Esperado (probado en PG16) | Resultado en VAL (PG15) |
|---|---|---|---|
| A1 | Sentencias de arranque del nodo como rol 1 | Dos NOTICE, sin error | |
| A2 | `ALTER TABLE ... ADD COLUMN` sobre una tabla del admin | `must be owner of table` (F3). Si la tabla la creó el nodo, es del rol 1 y funciona | |
| A3 | Rol 1 se conecta a `<app-db>` | Rechazado | |
| B1 | Rol 2 lee `<proj1-schema>.demo_rag_vectors` | `permission denied for schema` | |
| B2 | Nodo con table name `<proj1-schema>.demo_rag_vectors` (rol 2) | `permission denied for schema` en la primera sentencia (F4) | |
| B3 | Nombre sin esquema como rol 2 | Resuelve al esquema del rol 2 o a NULL | |
| B4 | `CREATE TABLE` en `public` | `permission denied for schema public` | |
| B5 | Rol 2 lista las tablas de vectores que puede leer | No aparecen las del proyecto 1 | |

Para B2 dentro de n8n: en una copia del probe con la credencial del rol 2, pon *Table Name* = `<proj1-schema>.demo_rag_vectors` y ejecútalo. Esperado: el nodo falla con el mismo error.

📸 Capturas: los errores de B1 y B2, tanto en SQL como en la ejecución de n8n.

### 6.3 Cómo leer los resultados

- Si en I1 sale la contraseña: es lo esperado. Dentro de una credencial de proyecto, todos los usuarios ven todo. Hoy, aislar por persona exige **una credencial y un rol de BBDD por cada grupo de personas que puedan ver los mismos datos** (segregación estática, opción A del documento de la BBDD de casos de uso).
- Si B1/B2 fallan por permisos: la frontera de proyecto se sostiene en la BBDD, haga lo que haga el workflow.
- Si algo de la parte B funciona: para, anótalo y revisa los grants con la consulta 8 de inspección como admin.

---

## 7. Limpieza

Ejecuta `sql/03_cleanup.sql` con `<demo-tag>` = `val-demo-1`, o borra la tabla de la demo. Desactiva o borra los workflows de la demo si no se van a reutilizar.

---

## 8. Resolución de problemas

| Error | Causa | Solución |
|---|---|---|
| `permission denied for schema <x>` al insertar o recuperar | Al rol le falta CREATE en su esquema (F1), o el `search_path` apunta a otro sitio | Dar `USAGE, CREATE` en el esquema del proyecto; revisar el preflight |
| `permission denied for schema public` | Sin `search_path`, la tabla iría a `public` | Fijar el `search_path` del rol (plantilla de onboarding, parte C) |
| `must be owner of table` | Colecciones activadas sobre una tabla del admin (F3) | Desactivar colecciones; usar metadatos |
| `column does not have dimensions` | Crear HNSW sobre una tabla creada por el nodo (F2) | Precrear `vector(<dims>)` |
| `expected <n> dimensions, not <m>` | El modelo de embeddings no es el que se usó en la tabla existente | Usar el mismo modelo, o una tabla nueva |
| `Unsupported mime type` | Tipo de fichero no soportado por el loader (por ejemplo un `.md` enviado como `application/octet-stream`) | Usar `.txt`, `.pdf` o `.docx` |
| HTTP 429 o 504 del LLM gateway | Concurrencia o petición larga | Bajar *Embedding Batch Size*; reintentar |
| `ETIMEDOUT` hacia la BBDD | Red o egress | Ver [pgvector-connectivity-test](../pgvector-connectivity-test/) |
| El agente responde sin llamar a la herramienta | Prompt de sistema o modelo débil | Mantener el mensaje de sistema; activar *Return Intermediate Steps* |

---

## 9. Qué llevar después a la documentación del proyecto

- F1 a F6 confirmados o refutados en PostgreSQL 15, con capturas.
- Las tablas de resultados de la sección 6 rellenas.
- Id y dimensión del modelo de embeddings (cierra la Q5 para VAL).
- Candidatas al Decision Log: los roles de proyecto mantienen `CREATE` en su esquema (no hay rol de solo lectura con el nodo estándar); el contenido se separa con metadatos, no con colecciones; en producción las tablas se precrean con dimensión fija y HNSW; el `owner` se marca en la ingesta con *n8n User Auth*.
