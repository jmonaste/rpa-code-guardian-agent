# n8n + PostgreSQL/pgvector: cómo llegan los flujos a sus datos

Guía ilustrada del diseño de acceso a la base de datos de casos de uso: conexión para RAG, alta de proyectos, seguridad a nivel de fila (RLS) y ámbitos de datos.

!!! info "Estado"
    **Propuesta de diseño para discusión.** Alcance: la base PostgreSQL que usan los flujos de n8n para sus propios datos (`<usecase-db>`, con pgvector). La base de la aplicación de n8n (`<app-db>`) queda cerrada. Los hosts, nombres y credenciales son marcadores `<...>`.

## 1. La idea en una imagen

Cada **proyecto de n8n** tiene su propio **cajón** en la base de datos: un **esquema** de PostgreSQL y un **login técnico** (un rol) que solo abre ese cajón. En n8n, ese login se guarda como una **credencial** del proyecto.

```mermaid
flowchart TB
  subgraph N8N["n8n en OpenShift (main + workers)"]
    PA["Proyecto A<br/>credencial pg-rag-a<br/>se usa, no se ve"]
    PB["Proyecto B<br/>credencial pg-rag-b<br/>se usa, no se ve"]
  end
  subgraph UC["PostgreSQL de casos de uso (pgvector)"]
    SA["esquema proj_a<br/>vectores + memoria de chat"]
    SB["esquema proj_b<br/>vectores + memoria de chat"]
    KB["esquema shared_kb (opcional)<br/>una tabla; RLS decide qué filas ve cada rol"]
  end
  APP[("PostgreSQL de la aplicación<br/>estado de n8n")]
  PA -- "rol rag_a (TLS)" --> SA
  PB -- "rol rag_b (TLS)" --> SB
  PA -. "denegado" .-x SB
  PB -. "nunca accesible" .-x APP
  classDef proj fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef shared fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef closed fill:#F1EFE8,stroke:#5F5E5A,color:#444441,stroke-dasharray:4 3
  class PA,PB,SA,SB proj
  class KB shared
  class APP closed
```

!!! tip "Lo que hay que recordar"
    La base de datos nunca sabe **qué persona** pulsó "ejecutar". Solo ve el **rol que va dentro de la credencial**. Casi todas las reglas de esta guía salen de ahí.

### Conceptos clave

| Concepto | Qué es | Analogía |
|---|---|---|
| **Esquema** | Una carpeta con nombre dentro de la base, que contiene tablas | Un cajón del archivador |
| **Rol** | Un login de PostgreSQL. Aquí, una cuenta técnica por proyecto y entorno, p. ej. `rag_a_val` | Una llave |
| **GRANT** | El permiso para usar un esquema o una tabla. Sin grant, no hay acceso [10] | Qué cajones abre la llave |
| **RLS** | Un filtro en una tabla que oculta filas concretas a un rol [7][8] | Páginas del cajón que no puedes ver |
| **search_path** | El esquema por defecto de un rol. Con `search_path = proj_a`, la tabla `n8n_vectors` es `proj_a.n8n_vectors` [9] | — |
| **Credencial de n8n** | Guarda host, usuario y contraseña. Compartida con un proyecto, sus miembros la usan en los nodos, pero no ven ni editan sus datos [1] | — |
| **Embedding / pgvector** | Un embedding convierte un texto en una lista de números. pgvector los guarda y busca los más cercanos, es decir, de significado parecido | — |
| **Índice HNSW** | Índice rápido de "vecinos más cercanos aproximados". Cada índice cubre vectores de un solo tamaño, por eso la columna se declara con tamaño fijo, p. ej. `vector(1536)` [13] | — |

## 2. Qué pasa cuando un flujo lee datos

Cada consulta atraviesa tres puertas, en orden. Si una dice que no, el flujo se para ahí o, en el caso de la RLS, simplemente no ve esos datos.

```mermaid
flowchart LR
  W["Flujo<br/>el nodo PGVector pregunta"] --> C["Credencial<br/>entra como rol rag_a"]
  C --> G1{"Puerta 1: CONNECT<br/>¿puede entrar en la base?"}
  G1 -- sí --> G2{"Puerta 2: GRANT<br/>¿puede abrir el esquema?"}
  G2 -- sí --> G3{"Puerta 3: RLS<br/>¿qué filas?"}
  G3 -- filas visibles --> R["Las filas vuelven al nodo<br/>y al agente de IA"]
  G1 -- no --> E1["login rechazado"]
  G2 -- no --> E2["permission denied"]
  G3 -- no --> E3["fila oculta sin error"]
  classDef gate fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef err fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef hide fill:#FAEEDA,stroke:#854F0B,color:#633806
  class G1,G2,G3 gate
  class E1,E2 err
  class E3 hide
```

Las puertas 1 y 2 separan proyectos. La puerta 3 (RLS) solo hace falta cuando varios roles leen la misma tabla.

!!! note "¿Por qué esquemas y no RLS para separar proyectos?"
    La puerta 2 da un error claro y visible, es fácil de auditar (`\dn+` lista quién puede abrir qué) y no cuesta nada en tiempo de consulta. La RLS se reserva para lo único que los esquemas no cubren: una tabla compartida por varios proyectos.

### ¿Por qué `search_path`?

El nodo PGVector de n8n permite elegir nombre de tabla, colección y columnas, pero **no el esquema** [5]. PostgreSQL resuelve los nombres de tabla sin esquema con el `search_path` del rol [9]. Cada rol de proyecto tiene `search_path = su esquema`, así que la misma plantilla de flujo con la tabla `n8n_vectors` cae en el cajón correcto de cada proyecto, sin tocarla.

## 3. Conectar n8n a la base

```mermaid
flowchart LR
  subgraph NS["Namespace de OpenShift (queue mode)"]
    M["main<br/>editor, Test connection"]
    W1["worker 1<br/>ejecuta nodos PGVector / Postgres"]
    W2["worker 2<br/>ejecuta nodos PGVector / Postgres"]
  end
  DB[("Base de casos de uso<br/>PostgreSQL gestionado<br/>puerto no estándar")]
  M -- "TLS, bundle de CA en el pod" --> DB
  W1 -- "TLS, bundle de CA en el pod" --> DB
  W2 -- "TLS, bundle de CA en el pod" --> DB
  FW["regla de cortafuegos:<br/>namespace → host de la base"] -.- DB
  classDef pod fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef note fill:#FAEEDA,stroke:#854F0B,color:#633806
  class M,W1,W2 pod
  class FW note
```

En queue mode, las ejecuciones de producción corren en los workers [6], mientras que acciones del editor como *Test connection* corren en main. Por eso la confianza TLS y la salida de red tienen que funcionar en **todos** los pods.

| Campo de la credencial | Valor | Por qué |
|---|---|---|
| Host / puerto / base | `<db-host>` / `<usecase-db-port>` / `<usecase-db>` | Una sola regla de cortafuegos sirve para todos los proyectos |
| Usuario | `rag_<proj>_<env>` | El rol decide el cajón |
| Contraseña | Almacén de contraseñas; más adelante, un gestor de secretos | Nunca en el JSON del flujo ni en Git |
| SSL | *Require*; nunca "ignore SSL issues" | Protege los datos en tránsito |
| Máximo de conexiones | Bajo (p. ej. 5) + `CONNECTION LIMIT` en el rol | workers × credenciales × pool debe quedar por debajo del límite de la base |

**Quién la crea:** el administrador de la plataforma crea la credencial y la comparte con el proyecto. Los miembros la usan en sus nodos, pero no pueden abrirla ni crear sus propias credenciales de base de datos, porque nunca reciben contraseñas.

### Qué nodo de n8n para qué

| Necesidad | Nodo | Nota |
|---|---|---|
| Cargar documentos | PGVector Vector Store, *Insert* + Data Loader + Embeddings | Poner `owner`, `classification` y `source` en los metadatos |
| Responder preguntas (RAG) | PGVector Vector Store, *Retrieve as Tool* | Conectado al agente de IA |
| Memoria de chat | Postgres Chat Memory | Tabla `n8n_chat_histories` |
| Embeddings | Nodo OpenAI Embeddings apuntando al gateway LLM interno | Un modelo por tabla: el tamaño del vector es fijo |

## 4. Alta de un proyecto, paso a paso

1. **Intake aprobado** (responsable del caso de uso): caso de uso, proyecto de n8n, propietario de los datos, **clasificación**, fuentes y retención.
2. **Crear el rol** (equipo de plataforma): `rag_<proj>_<env>`. En la fase 1, por petición al equipo de BBDD, que es lo más seguro.
3. **Ejecutar el SQL de alta** (equipo de plataforma): esquema, grants, `search_path`, tablas e índices creados de antemano y un comentario en el esquema con propietario y clasificación. Plantilla: [`rag_onboarding_template.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/rag_onboarding_template.sql).
4. **Crear la credencial en n8n** (equipo de plataforma): contraseña al almacén y credencial compartida **solo** con ese proyecto.
5. **Probar el aislamiento** (equipo de plataforma): insertar y recuperar funcionan, y leer el esquema de otro proyecto da *permission denied*.
6. **Construir con plantillas** (equipo del caso de uso): plantillas de carga y de consulta, sin cambios.
7. **Registrar** (equipo de plataforma): proyecto, rol, esquema, clasificación, propietario y fecha.

!!! warning "¿Por qué no dejar que el equipo cree los roles?"
    Haría falta `CREATEROLE`. Antes de PostgreSQL 16, ese privilegio permite modificar **cualquier** rol que no sea superusuario en la instancia [11], incluido el usuario de la base de la aplicación de n8n si ambas bases comparten instancia. Solo es seguro en PostgreSQL 16+ o con la base de casos de uso en su propia instancia.

**Baja:** dejar de compartir y borrar la credencial → bloquear el rol → conservar el esquema durante la retención → borrar esquema y rol.

### Qué hay dentro del cajón de cada proyecto

| Objeto | Contenido | Por qué se crea de antemano |
|---|---|---|
| `n8n_vectors` | `id`, `text`, `metadata` (JSON), `embedding` (vector de tamaño fijo) | Con tamaño fijo, un índice HNSW cubre todas las filas [13] |
| Índice HNSW sobre `embedding` | Búsqueda rápida por similitud | Sin él, cada pregunta recorre la tabla entera |
| Índice GIN sobre `metadata` | Filtros rápidos por propietario, clasificación y fuente | Filtros de metadatos y RLS |
| `n8n_chat_histories` | Memoria de conversación por sesión | Mismo cajón que los vectores |

## 5. Seguridad a nivel de fila (RLS)

La RLS solo hace falta en la tabla **compartida**. Cada fila indica en sus metadatos qué roles pueden leerla, y la base aplica esa regla en cada consulta automáticamente.

| Fila | Documento | `allowed_roles` en metadatos | ¿Lo ve rag_a? | ¿Lo ve rag_b? |
|---|---|---|---|---|
| 1 | Política de viajes | rag_a, rag_b | ✅ | ✅ |
| 2 | Especificación del proyecto A | rag_a | ✅ | ❌ |
| 3 | Costes del proyecto B | rag_b | ❌ | ✅ |
| 4 | Manual de calidad | rag_a, rag_b | ✅ | ✅ |

```sql
CREATE POLICY kb_read ON shared_kb.n8n_vectors FOR SELECT
  USING ((metadata -> 'allowed_roles') ? current_user);   -- ¿está mi rol en la lista?
```

### Un efecto secundario: menos resultados de los pedidos

```mermaid
flowchart LR
  Q["El agente pide<br/>los 5 fragmentos más parecidos"] --> IDX["El índice HNSW elige<br/>los 5 más cercanos"]
  IDX --> R1["1 visible"]
  IDX --> R2["2 oculto por RLS"]
  IDX --> R3["3 visible"]
  IDX --> R4["4 oculto por RLS"]
  IDX --> R5["5 oculto por RLS"]
  R1 --> OUT["El agente recibe 2, no 5<br/>solución: búsqueda iterativa de pgvector 0.8+"]
  R3 --> OUT
  classDef ok fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef no fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef warn fill:#FAEEDA,stroke:#854F0B,color:#633806
  class R1,R3 ok
  class R2,R4,R5 no
  class OUT warn
```

Con índices aproximados, el filtrado ocurre después de recorrer el índice, así que pueden volver menos filas de las pedidas [13]. Desde pgvector 0.8, la búsqueda iterativa sigue buscando filas visibles hasta un límite configurable. Conviene confirmar qué versión de pgvector está instalada.

### Qué puede y qué no puede hacer la RLS hoy

| Separar datos entre… | ¿Posible hoy? | Cómo |
|---|---|---|
| Proyectos | ✅ | Esquemas y grants, sin RLS |
| Proyectos que leen una misma tabla compartida | ✅ | RLS sobre el rol (`current_user`) |
| Personas que ejecutan el mismo flujo | ❌ | n8n no pasa la persona a una credencial de base de datos. Existen los "end-user credentials" de n8n, pero solo para credenciales OAuth y en preview [4]. Ver §6.4 |

## 6. Ámbitos de datos: separar el flujo de los datos

Requisito: un usuario puede compartir un **flujo**, pero quien lo ejecute solo debe llegar a los **datos para los que tiene permiso**. Todo conjunto de datos tiene **clasificación** y **propietario**. Se proponen tres ámbitos:

```mermaid
flowchart TB
  MINE["Míos<br/>datos que he cargado yo<br/>solo los leo yo"]
  SHARED["Compartidos por mí<br/>mis datos, concedidos a personas o grupos<br/>yo decido y puedo retirarlo"]
  PUBLIC["Para todos<br/>publicados para todos los usuarios<br/>dentro del techo de clasificación"]
  READ["Lo que mi flujo puede leer =<br/>míos + compartidos conmigo + para todos"]
  MINE --> READ
  SHARED --> READ
  PUBLIC --> READ
  classDef mine fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef shared fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef pub fill:#FAEEDA,stroke:#854F0B,color:#633806
  classDef total fill:#1F3864,stroke:#1F3864,color:#FFFFFF
  class MINE mine
  class SHARED shared
  class PUBLIC pub
  class READ total
```

"Compartidos por mí", visto desde el lado de quien lee, es "compartidos conmigo".

### El problema del diseño actual

```mermaid
flowchart TB
  subgraph RISK["Riesgo: la credencial viaja con el flujo"]
    direction TB
    A1["Ana (proyecto A) comparte su flujo<br/>con pg-rag-a dentro"] --> A2["Ben (proyecto B) lo ejecuta<br/>la base ve el rol rag_a"] --> A3["Ben lee los datos de Ana<br/>aunque nadie se los ha concedido"]
  end
  subgraph TARGET["Objetivo: viaja el flujo, los datos se quedan"]
    direction TB
    B1["Ana comparte una plantilla<br/>JSON sin credenciales, o por CI/CD"] --> B2["Ben la importa en el proyecto B<br/>se ejecuta con pg-rag-b, rol rag_b"] --> B3["Ben lee sus datos<br/>+ los compartidos con él + los públicos"]
  end
  classDef bad fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef good fill:#E1F5EE,stroke:#0F6E56,color:#085041
  class A3 bad
  class B3 good
```

El mismo flujo da resultados distintos según quién lo ejecute. Eso es lo que significa "separar el flujo de los datos".

!!! danger "Por qué el riesgo es real"
    La documentación de n8n dice que compartir un flujo permite a sus editores usar **todas** las credenciales que contiene, incluso las que no se han compartido con ellos. No pueden editar esos nodos, pero sí ejecutar el flujo [2]. Dentro de un proyecto de equipo es distinto: los miembros no pueden ejecutar un flujo con la credencial personal de un compañero que no se ha compartido con ellos [3]. Hay que comprobar el comportamiento en la versión de n8n que uséis (prueba T10).

### Modelo objetivo: un registro de datasets

Dos tablas pequeñas de la plataforma describen los datos, y una sola política RLS las aplica:

| Tabla | Columnas |
|---|---|
| `datasets` | `dataset_id` · nombre · `owner` · `classification` · `scope` (private / shared / public) · fuente · retención |
| `grants` | `dataset_id` → principal (usuario, grupo o proyecto) · concedido por · fecha. "Compartido por mí" es una fila aquí |

Cada fila de vectores lleva su `dataset_id`. Una fila es visible si quien lee es el **propietario** del dataset, **o** es **público**, **o** existe un **grant** para quien lee. En los tres casos, la clasificación tiene que estar dentro del techo del entorno.

```sql
USING ( d.classification_rank <= kb.max_rank()        -- techo de clasificación
        AND ( d.owner = kb.caller()                     -- míos
           OR d.scope = 'public'                        -- para todos
           OR EXISTS (grant para kb.caller()) ) )       -- compartidos conmigo
```

- **Todo dataset tiene propietario y clasificación:** ambas columnas son obligatorias (`NOT NULL`). Sin ellas, el dataset no se puede registrar.
- **Solo escribe el propietario:** una segunda política (`FOR INSERT/UPDATE/DELETE`) acepta filas solo de datasets de quien llama. La carga se rechaza si el dataset no está registrado o su clasificación supera el techo.
- **El registro se protege a sí mismo:** los roles no pueden escribir directamente en `datasets` ni en `grants`. Llaman a funciones (`SECURITY DEFINER` [12]) que comprueban que quien llama es el propietario. Si no, un rol podría darse acceso a sí mismo. Publicar algo "para todos" pasa por un paso de aprobación.
- **Retirar un permiso es inmediato:** al borrar un grant, las filas dejan de verse en la siguiente consulta.

### 6.4 La pregunta clave: ¿quién es `kb.caller()`?

```mermaid
flowchart TB
  subgraph OA["Opción A: quien llama es el proyecto"]
    direction TB
    a1["el flujo se ejecuta en el proyecto B"] --> a2["la base ve current_user = rag_b"]
    a3["funciona hoy, sin componentes nuevos<br/>míos = datos de mi proyecto<br/>requiere: compartir flujos solo como plantilla"]
  end
  subgraph OB["Opción B: quien llama es la persona"]
    direction TB
    b1["un nodo propio sabe quién ejecuta el flujo"] --> b2["pasa app.user a la sesión de la base"]
    b3["acceso real por persona<br/>la identidad sale de n8n, no se escribe a mano<br/>requiere: tipo de credencial propio + regla en CI/CD"]
  end
  classDef a fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef b fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  class a1,a2,a3 a
  class b1,b2,b3 b
```

Propuesta: empezar por A y diseñar el registro para que un principal pueda ser también una persona. Así se puede añadir B más adelante sin cambiar el modelo de datos.

- **Opción A, granularidad:** todos los miembros del proyecto tienen el mismo acceso. Cumple el requisito solo si pertenecer al proyecto equivale a tener permiso sobre los datos. El acceso por persona necesita la opción B.
- **Opción B, condición:** cualquiera que tenga la credencial podría lanzar SQL con el nodo Postgres estándar y hacerse pasar por otra persona. Por eso el nodo propio necesita **su propio tipo de credencial**, que los nodos estándar no puedan usar. Además, la identidad la tiene que fijar una función de confianza de la base, y el rol que hay detrás no debe poder leer las tablas directamente.
- **Ejecuciones programadas y webhooks:** no hay ninguna persona detrás. Corren como el proyecto (A) o como una identidad de servicio declarada. Los "end-user credentials" de n8n no cubren esto hoy: solo son para OAuth, de Enterprise y en preview [4].

!!! warning "Riesgos que el diseño no elimina"
    - **Copias:** quien lee datos compartidos puede copiarlos a su propio esquema. Los grants controlan quién lee, no lo que pasa después. Mitigación: la clasificación viaja con los datos, controles en CI/CD y registro de auditoría.
    - **Memoria de chat:** `n8n_chat_histories` está en el esquema del proyecto, así que cualquier miembro podría leer todas las conversaciones con un nodo Postgres. Los datos personales de los chats necesitan su propia regla: sesiones por usuario o una memoria aparte.

### Preguntas para el equipo que desarrolla un nodo Postgres propio

1. ¿El nodo etiqueta la clasificación al cargar datos, filtra al leer, o las dos cosas?
2. ¿De dónde saca la identidad de quien ejecuta el flujo (ejecución manual, chat o formulario, webhook, programada)?
3. ¿Usa una sola credencial técnica y filtra en SQL, o credenciales por usuario?
4. ¿Cubre RAG (embeddings y búsqueda por similitud) o solo el nodo Postgres?
5. ¿Usa las mismas etiquetas que los esquemas del bucket de S3, para que los embeddings las hereden?
6. ¿En qué estado está y en qué entornos estará disponible?

## 7. Próximos pasos

### Pruebas en validación

| # | Prueba | Resultado esperado |
|---|---|---|
| T1 | Test connection con SSL obligatorio | OK |
| T2 | Insertar en la tabla creada de antemano | Filas en `proj.n8n_vectors`, nada en `public` |
| T3 | Lo mismo, sin CREATE en el esquema | Indica si es posible un rol de solo lectura |
| T4 | Retrieve as tool desde un agente de IA | Resultados con metadatos |
| T5 | El rol A lee el esquema B | permission denied |
| T6 | El rol A se conecta a la base de la aplicación | Rechazado |
| T7 | Tabla compartida con RLS, dos roles | Cada uno ve solo sus filas; revisar cuántos resultados vuelven |
| T8 | Ejecuciones en paralelo en dos workers | Dentro del límite de conexiones |
| T9 | Registro + RLS: datasets privados, concedidos y públicos | Míos + concedidos + públicos, nada más |
| T10 | Flujo compartido de A a B con la credencial de A | Muestra el riesgo de la figura de §6 |

Para comprobar la conectividad desde el namespace, ver el [procedimiento de prueba de conectividad](https://github.com/jmonaste/rpa-code-guardian-agent/tree/main/docs/pgvector-connectivity-test).

### Preguntas abiertas

| # | Pregunta | A quién |
|---|---|---|
| Q1 | Versiones de PostgreSQL y pgvector de la base gestionada | Equipo de BBDD |
| Q2 | ¿Creación de roles delegada o una petición por rol? ¿Instancia propia para la base de casos de uso en producción? | Equipo de BBDD, Seguridad |
| Q3 | `max_connections` y límites por rol | Equipo de BBDD |
| Q4 | ¿Se acepta un rol técnico por proyecto como cuenta de servicio? | Seguridad |
| Q5 | Modelo de embeddings y tamaño de vector que ofrece el gateway LLM | Equipo de la plataforma LLM |
| Q6 | ¿Se puede restaurar un solo esquema? | Equipo de BBDD |
| Q7 | ¿Quien llama es el proyecto (A) o la persona (B)? ¿Quién aprueba los datasets "para todos"? | Product owner, Seguridad |

### Siguientes pasos sugeridos

1. Resolver las preguntas sobre el nodo propio y alinear etiquetas y origen de la identidad.
2. Prototipar registro + RLS (opción A) en validación y ejecutar T1–T10.
3. Decidir con Seguridad el modelo de quien llama (A o B) antes de dar de alta usuarios reales.

## Referencias

Documentación oficial consultada el 2026-12-01. El comportamiento de n8n puede variar entre versiones: compruébalo en la que uséis.

1. [n8n — Share credentials securely](https://docs.n8n.io/administer/manage-credentials/share-credentials-securely)
2. [n8n — Share workflows with others](https://docs.n8n.io/build/manage-workflows/share-with-others)
3. [n8n — Use personal credentials in projects](https://docs.n8n.io/administer/manage-credentials/use-personal-credentials-in-projects)
4. [n8n — End-user credentials](https://docs.n8n.io/administer/manage-credentials/end-user-credentials)
5. [n8n — PGVector Vector Store node](https://docs.n8n.io/integrations/builtin/cluster-nodes/root-nodes/n8n-nodes-langchain.vectorstorepgvector/)
6. [n8n — Queue mode](https://docs.n8n.io/hosting/scaling/queue-mode/)
7. [PostgreSQL — Row Security Policies](https://www.postgresql.org/docs/current/ddl-rowsecurity.html)
8. [PostgreSQL — CREATE POLICY](https://www.postgresql.org/docs/current/sql-createpolicy.html)
9. [PostgreSQL — Schemas y search path](https://www.postgresql.org/docs/current/ddl-schemas.html)
10. [PostgreSQL — Privileges](https://www.postgresql.org/docs/current/ddl-priv.html)
11. [PostgreSQL 16 — Release notes (restricción de CREATEROLE)](https://www.postgresql.org/docs/16/release-16.html)
12. [PostgreSQL — CREATE FUNCTION (SECURITY DEFINER)](https://www.postgresql.org/docs/current/sql-createfunction.html)
13. [pgvector — README](https://github.com/pgvector/pgvector)
