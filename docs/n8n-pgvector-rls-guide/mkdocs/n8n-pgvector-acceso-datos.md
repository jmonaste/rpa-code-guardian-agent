# n8n + PostgreSQL/pgvector: cómo llegan los flujos a sus datos

!!! tip "¿Poco tiempo?"
    Lee primero [requisitos, opciones y restricciones](n8n-acceso-datos-opciones.md).

Guía ilustrada del diseño de acceso a la base de datos de casos de uso: conexión para RAG, alta de proyectos, seguridad a nivel de fila (RLS) y ámbitos de datos.

!!! info "Estado"
    **Propuesta de diseño para discusión.** Alcance: la base PostgreSQL que usan los flujos de n8n para sus propios datos (`<usecase-db>`, con pgvector). La base de la aplicación de n8n (`<app-db>`) queda cerrada. Los hosts, nombres y credenciales son marcadores `<...>`. **Versión objetivo: PostgreSQL 15**; todo se ha probado en PostgreSQL 15.20 con pgvector 0.8.0, y también en PostgreSQL 16 con pgvector 0.6.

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

### Cómo organiza PostgreSQL las cosas

```mermaid
flowchart TB
  subgraph INST["Instancia PostgreSQL: un servidor, un puerto"]
    direction TB
    ROLES["Roles (logins): rag_a, rag_b, admin de plataforma…<br/>se definen una vez para toda la instancia"]
    subgraph APPDB["base app-db"]
      APPS["esquema public<br/>tablas propias de n8n"]
    end
    subgraph UCDB["base usecase-db (extensión vector)"]
      PUB["esquema public<br/>tipo vector y sus operadores; nadie crea tablas aquí"]
      SA["esquema proj_a<br/>n8n_vectors · n8n_chat_histories · índices"]
      SB["esquema proj_b<br/>n8n_vectors · n8n_chat_histories · índices"]
      KBS["esquema kb<br/>datasets · grants · n8n_vectors compartida"]
    end
  end
  classDef inst fill:#F1EFE8,stroke:#5F5E5A,color:#444441
  classDef proj fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef kb fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  class ROLES,APPS,PUB inst
  class SA,SB proj
  class KBS kb
```

| Nivel | Qué es | Qué implica en este diseño |
|---|---|---|
| **Instancia** | Un proceso servidor de PostgreSQL en un host y un puerto | **Los roles pertenecen a la instancia**, no a una base. Un rol puede conectarse a cualquier base en la que tenga `CONNECT` |
| **Base de datos** | Una conexión abre exactamente **una** base. Una consulta no puede leer tablas de otra base sin extensiones adicionales | La base de la aplicación y la de casos de uso son bases distintas: un **muro** entre las tripas de n8n y los datos de los flujos |
| **Esquema** | Un espacio de nombres dentro de una base [9]. El mismo nombre de tabla puede existir en varios esquemas (`proj_a.n8n_vectors`, `proj_b.n8n_vectors`) | Los esquemas separan proyectos **por permisos**, no físicamente. Dentro de una base, un rol con permisos en dos esquemas puede cruzarlos |
| **Objetos** | Tablas, índices, vistas, secuencias y funciones viven en un esquema | Las tablas de cada proyecto viven en su propio esquema |
| **Extensiones** | Se instalan por base. `CREATE EXTENSION vector` deja el tipo `vector` y sus operadores en un esquema, normalmente `public` | Los roles de proyecto necesitan **USAGE** (no CREATE) en ese esquema, y tenerlo en su `search_path`, o no encuentran el tipo `vector` |

Los permisos se comprueban por capas [10]: `CONNECT` en la base → `USAGE` (ver objetos) y `CREATE` (crear objetos) en el esquema → `SELECT/INSERT/UPDATE/DELETE` en la tabla → RLS en las filas.

## 2. Qué pasa cuando un flujo lee datos

Cada consulta atraviesa tres puertas, en orden. Si una dice que no, el flujo se para ahí o, en el caso de la RLS, simplemente no ve esos datos.

```mermaid
flowchart TB
  W["Flujo: el nodo PGVector pregunta<br/>su credencial entra como rol rag_a"]
  W --> G1["Puerta 1: CONNECT<br/>¿puede este rol entrar en la base?"]
  G1 -- sí --> G2["Puerta 2: GRANT<br/>¿puede abrir este esquema y tabla?"]
  G2 -- sí --> G3["Puerta 3: RLS<br/>¿qué filas puede ver?"]
  G3 -- filas visibles --> R["Las filas vuelven al nodo y al agente de IA"]
  G1 -- no --> E1["login rechazado"]
  G2 -- no --> E2["permission denied"]
  G3 -- otras filas --> E3["ocultas sin error"]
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

El nodo PGVector de n8n permite elegir nombre de tabla, colección y columnas, pero no tiene un campo para el esquema [5] (en n8n 2.44.5, `esquema.tabla` también vale como nombre de tabla). PostgreSQL resuelve los nombres de tabla sin esquema con el `search_path` del rol [9]. Cada rol de proyecto tiene `search_path = su esquema, public`, así que la misma plantilla de flujo con la tabla `n8n_vectors` cae en el cajón correcto de cada proyecto, sin tocarla. El esquema del proyecto va primero, así que las tablas se buscan y se crean ahí. `public` va segundo solo para que se encuentre el tipo `vector` de la extensión.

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

### Quién crea la credencial y por qué

El **equipo de plataforma** crea todas las credenciales de base de datos. Los usuarios nunca reciben contraseñas:

- **No se usan fuera de n8n.** Quien conoce la contraseña puede conectarse con cualquier cliente, copiarla en scripts u otras credenciales y saltarse los controles de la plataforma.
- **La rotación no depende de personas.** La plataforma cambia la contraseña y actualiza la credencial; nadie más tiene que hacer nada.
- **Que alguien se vaya no cuesta nada.** Un miembro que se va nunca vio la contraseña, así que no hay que rotarla.
- **Trazabilidad.** Cada sesión en la base corresponde a un rol de proyecto conocido.

Hay dos formas de darle la credencial al proyecto:

| | Creada **en** el proyecto (API o interfaz) | Propiedad del admin de plataforma y **compartida** con el proyecto (interfaz) |
|---|---|---|
| Los miembros la usan | Sí | Sí |
| Los miembros la pueden cambiar | Los Admin y Editor del proyecto pueden modificar y borrar las credenciales del proyecto [14] | No: solo "can use" [1] |
| ¿Se puede automatizar? | Sí: la API pública crea una credencial directamente en un proyecto (`projectId`) [15] | En parte: la API pública no tiene operación de compartir [15], así que compartir es un clic manual |

El secreto queda oculto en los dos casos: la API pública nunca devuelve los datos de una credencial [15].

**¿Será siempre manual?** No. Un script de alta o un flujo de n8n solo para administradores puede hacerlo: generar la contraseña → crear o asignar el rol → guardar la contraseña en el almacén → crear la credencial en el proyecto con la API pública [15]. El precio de la vía automática es que los Editor del proyecto podrían reapuntar la credencial, por ejemplo cambiándole el host. Mitigaciones: el clúster solo llega a destinos con una regla de cortafuegos explícita, y una comprobación periódica avisa cuando una credencial cambia. Para proyectos sensibles, se mantiene la vía manual de compartir.

### ¿Y los flujos personales?

El espacio personal de cada usuario es un proyecto personal. Recomendación:

- **Sin credenciales de base de datos en espacios personales.** Los datos reales viven solo en proyectos de equipo, donde pertenecer al proyecto es el control de acceso.
- **Para prototipar** en el espacio personal se usan datos sintéticos, o un esquema `sandbox` compartido con datos sintéticos que se vacía periódicamente.
- **No un rol de base de datos por persona.** Serían cientos de cuentas, algo que los equipos de BBDD y de Seguridad suelen rechazar, y los datos pasarían a ser de personas en lugar de proyectos. Si alguien necesita datos reales privados, se crea un **proyecto de equipo con un solo miembro**: aplica el mismo modelo.

### Rotación de credenciales

Las credenciales **deben** rotar: periódicamente, según exija la política de seguridad, y de inmediato si se sospecha una exposición. Dos formas:

1. **Rotación por script.** Nueva contraseña → `ALTER ROLE … PASSWORD` [18] → actualizar la credencial con la API pública (`PATCH /credentials/{id}`) [15] → guardarla en el almacén. Para evitar ejecuciones fallidas durante el cambio, cada proyecto tiene **dos logins** (`rag_a_1`, `rag_a_2`) miembros de un **rol de grupo** `rag_a` (`NOLOGIN`) que tiene todos los permisos [17]. Se rota el login que no se usa, se apunta la credencial a él y luego se desactiva el anterior.

    En **PostgreSQL 15**, el admin de la plataforma no puede cambiar la contraseña de otro rol sin `CREATEROLE`. Por eso el script de rotación se conecta **como el login que no se usa** y cambia su propia contraseña (`ALTER ROLE CURRENT_USER PASSWORD …`), algo que cualquier rol puede hacer [18].
2. **Secretos externos** (n8n Enterprise). Los campos de la credencial referencian `{{ $secrets.<vault>.<secret> }}` [16]. Entre los almacenes admitidos está HashiCorp Vault [16], y un vault de proyecto limita sus secretos a las credenciales de ese proyecto [16]. La rotación pasa entonces a hacerse en el vault. La documentación no dice cada cuánto vuelve a leer n8n los secretos, así que hay que probarlo antes de confiar en ello.

### Qué nodo de n8n para qué

| Necesidad | Nodo | Nota |
|---|---|---|
| Cargar documentos | PGVector Vector Store, *Insert* + Data Loader + Embeddings | Poner `owner`, `classification` y `source` en los metadatos |
| Responder preguntas (RAG) | PGVector Vector Store, *Retrieve as Tool* | Conectado al agente de IA |
| Memoria de chat | Postgres Chat Memory | Tabla `n8n_chat_histories` |
| Embeddings | Nodo OpenAI Embeddings apuntando al gateway LLM interno | Un modelo por tabla: el tamaño del vector es fijo |

## 4. Alta de un proyecto, paso a paso

1. **Intake aprobado** (responsable del caso de uso): caso de uso, proyecto de n8n, propietario de los datos, **clasificación**, fuentes y retención.
2. **Obtener los roles** (equipo de BBDD, parte A de la plantilla): un rol de grupo `rag_<proj>_<env>` y dos logins, con `ADMIN OPTION` sobre el grupo para el admin de la plataforma. Las opciones están más abajo.
3. **Ejecutar el SQL de alta** (equipo de plataforma, parte B): pertenencias, esquema, permisos al rol de grupo, tablas e índices creados de antemano y un comentario en el esquema con propietario y clasificación. Plantilla: [`rag_onboarding_template.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/rag_onboarding_template.sql).
4. **Primer acceso de cada login del proyecto** (equipo de plataforma, parte C): conectarse como cada login, cambiar la contraseña inicial y fijar su propio `search_path`. En PostgreSQL 15 solo puede hacerlo el propio rol (o uno con `CREATEROLE`).
5. **Crear la credencial en n8n** (equipo de plataforma): contraseña al almacén y credencial compartida **solo** con ese proyecto.
6. **Probar el aislamiento** (equipo de plataforma): insertar y recuperar funcionan, y leer el esquema de otro proyecto da *permission denied*.
7. **Construir con plantillas** (equipo del caso de uso): plantillas de carga y de consulta, sin cambios.
8. **Registrar** (equipo de plataforma): proyecto, roles, esquema, clasificación, propietario y fecha.

### ¿Puede el equipo de plataforma crear los roles?

En parte. El esquema, las tablas y los permisos ya son nuestros. Crear **roles** necesita permisos adicionales.

!!! info "Qué permite PostgreSQL 15 (probado en 15.20)"
    | Acción del admin de la plataforma **sin** `CREATEROLE` | PostgreSQL 15 |
    |---|---|
    | Crear un rol | ❌ *permission denied to create role* |
    | Cambiar la contraseña de otro rol | ❌ *permission denied* |
    | Fijar el `search_path` de otro rol | ❌ *permission denied* |
    | Añadir o quitar miembros de un grupo sobre el que tiene `ADMIN OPTION` | ✅ |
    | Conceder permisos sobre sus propios esquemas, tablas y funciones | ✅ |

    | Acción de un login de proyecto **sobre sí mismo** | PostgreSQL 15 |
    |---|---|
    | Cambiar su propia contraseña | ✅ |
    | Fijar su propio `search_path` | ✅ |

    Por eso la plantilla se divide en una parte del equipo de BBDD (crear roles), una de la plataforma (pertenencias, esquema, permisos) y una que cada login ejecuta una vez sobre sí mismo.

| Opción | Cómo funciona | Riesgo | Esfuerzo |
|---|---|---|---|
| A. Una petición por rol | El equipo de BBDD crea cada rol | Ninguno añadido | Lento: una petición por proyecto |
| B. `CREATEROLE` para la plataforma | El equipo de BBDD da `CREATEROLE` al rol de admin de la plataforma | Antes de PostgreSQL 16 puede modificar **cualquier** rol que no sea superusuario en la instancia, incluido el de la base de la aplicación [11]. Desde la 16 solo gestiona los roles que creó o administra [11] | Rápido |
| C. Bolsa de roles creados de antemano | El equipo de BBDD crea una vez un lote de conjuntos **grupo + dos logins** (`rag_p01`, `rag_p01_1`, `rag_p01_2` … `rag_p20`), con `ADMIN OPTION` sobre cada grupo para el admin de la plataforma. Asignamos un conjunto a cada proyecto, damos al grupo su esquema y cada login pone su propia contraseña nueva, porque un rol puede cambiar su propia contraseña [18] | Sin privilegios añadidos. Los nombres de los roles no son los del proyecto, así que el registro de altas relaciona conjunto → proyecto. Cuando se acaba la bolsa, una petición para otro lote | Una petición por lote |
| D. Función "dispensadora" de roles | Un DBA crea una función `SECURITY DEFINER` [12], propiedad de un rol con `CREATEROLE`, que solo crea roles `rag_*` con atributos fijos. Nosotros solo tenemos `EXECUTE` | Acotado: no podemos tocar otros roles | Trabajo puntual del DBA |

**Recomendación para PostgreSQL 15:** C ahora (sin privilegios nuevos ni peticiones por proyecto), o A mientras haya pocos proyectos. **No usar B en PostgreSQL 15**: ahí `CREATEROLE` puede modificar cualquier rol que no sea superusuario en la instancia. D es la opción a largo plazo. B solo sería aceptable tras actualizar a PostgreSQL 16+, con la base de casos de uso en su propia instancia.

### Baja automatizada

La baja se puede automatizar salvo los pasos que necesitan permisos del equipo de BBDD:

1. **n8n:** borrar la credencial con la API pública (`DELETE /credentials/{id}`) [15].
2. **Rol:** quitar a los logins su pertenencia al grupo del proyecto (`REVOKE rag_<proj> FROM rag_<proj>_1, rag_<proj>_2`). El admin de la plataforma puede hacerlo en PostgreSQL 15 gracias a `ADMIN OPTION`, y el acceso termina al instante: probado, la siguiente conexión falla con *permission denied for database*. Después, el equipo de BBDD borra los roles o devuelve el conjunto a la bolsa, en una petición agrupada.
3. **Datos:** registrar una fecha `drop_after` del esquema en el registro. Un trabajo periódico de administración borra los esquemas que superan su retención. Los esquemas son nuestros, así que no hace falta petición.
4. **Disparo y registro:** se lanza desde el intake (proyecto cerrado) como flujo de n8n solo para administradores o como trabajo de CI, y se registra cada paso.

Cuando se va una **persona**, su acceso a n8n termina con el SSO. Los datasets de los que es propietaria (opción B de §6.5) hay que transferirlos al proyecto o al propietario de los datos.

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

!!! tip "Cómo construirla y operarla"
    La implementación paso a paso, la operación diaria y las pruebas automáticas están en §7.

### Qué puede y qué no puede hacer la RLS hoy

| Separar datos entre… | ¿Posible hoy? | Cómo |
|---|---|---|
| Proyectos | ✅ | Esquemas y grants, sin RLS |
| Proyectos que leen una misma tabla compartida | ✅ | RLS sobre el rol (`current_user`) |
| Personas que ejecutan el mismo flujo | ❌ | n8n no pasa la persona a una credencial de base de datos. Existen los "end-user credentials" de n8n, pero solo para credenciales OAuth y en preview [4]. Ver §6.5 |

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
  classDef total fill:#DCE3F0,stroke:#1F3864,stroke-width:2px,color:#1F3864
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

### Cómo cerrar el hueco

1. **Credenciales de base de datos solo en proyectos de equipo.** Los miembros nunca tienen contraseñas de base de datos, así que no pueden crear credenciales personales.
2. **No compartir fuera de su proyecto flujos que usen una credencial de base de datos.** Se comparte una **plantilla** (exportada sin credenciales) o se promociona por **Git/CI/CD**. A producción solo llegan flujos por el pipeline, con una regla: toda credencial de base de datos que use un flujo tiene que ser de su propio proyecto.
3. **Detectar lo que se escape.** Un trabajo periódico de administración lista con la API pública los flujos y las credenciales que usan sus nodos, y avisa si un flujo usa una credencial de otro proyecto o si una credencial cambia sin esperarlo.
4. **Solución de raíz: identificar a la persona.** Con la opción B (§6.5), que la credencial viaje ya no decide qué se ve. Los end-user credentials de n8n también lo resolverían si admitieran bases de datos; hoy solo son para OAuth [4].
5. **Comprobarlo en vuestra versión** con las pruebas T10 y T11.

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
- **Quién llama, dentro de las funciones:** en una función `SECURITY DEFINER`, `current_user` es el propietario de la función [12]. Por eso quien llama se toma de `session_user`, el login con el que conectó n8n. Propietarios y principales son el **rol de grupo** del proyecto, así que los dos logins del patrón de rotación ven los mismos datos.

!!! example "Implementación de referencia probada"
    [`dataset_registry_rls.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_rls.sql) implementa este modelo (opción A) y recoge las comprobaciones que superó en PostgreSQL 15.20 con pgvector 0.8.0 (y en PostgreSQL 16). Cada proyecto carga solo en sus datasets. Se rechazan las cargas por encima del techo y en datasets no registrados. Solo el propietario concede, y conceder o retirar se nota en la siguiente consulta. La búsqueda por similitud solo devuelve filas visibles, y un segundo login del mismo grupo ve lo mismo.

### 6.4 Cómo se gestionan los metadatos

**El registro es la fuente de verdad.** Propietario, clasificación, ámbito y retención viven **una sola vez** en `datasets`. Cada fila de vectores solo lleva su `dataset_id` y campos descriptivos. La RLS consulta el registro, así que reclasificar un dataset es **una sola actualización**, efectiva en la siguiente consulta.

Ejemplo de `metadata` de una fila:

```json
{
  "dataset_id": "6f1c…",
  "source": "s3://<bucket>/<prefix>/manual.pdf",
  "source_id": "manual.pdf#page=12",
  "ingested_by_workflow": "<workflow-id>"
}
```

| Pregunta | Respuesta |
|---|---|
| ¿Quién los pone? | El flujo de carga, en los metadatos del Default Data Loader. Pasa el `dataset_id` de un dataset registrado |
| ¿De dónde sale la clasificación? | De las etiquetas del origen, por ejemplo las de los objetos que se leen al cargar. Nunca se escribe a mano. Si el origen no la tiene, se rechaza el registro o se pide con un formulario |
| ¿Qué obliga la base de datos? | `WITH CHECK`: el dataset existe, quien llama es su propietario y la clasificación está dentro del techo. Un trigger anota la hora de carga y el rol que cargó (`current_user`), así que las filas no pueden mentir sobre quién las cargó |
| Cambió el origen | Se vuelve a cargar el dataset: borrar por `dataset_id` y cargar de nuevo |
| Reclasificación | Una actualización en `datasets`, registrada en una tabla de auditoría |
| Petición de borrado | Borrar por `dataset_id` (vectores y entrada del registro) |
| Rendimiento | Índice de expresión sobre `(metadata ->> 'dataset_id')` para la consulta de la RLS |

### 6.5 La pregunta clave: ¿quién es `kb.caller()`?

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
- **Ejecuciones programadas y webhooks:** no hay ninguna persona detrás. Corren como el proyecto (A) o como una identidad de servicio declarada. Si una persona lanza el webhook, los "end-user credentials" de n8n pueden identificarla cuando el disparador usa la autenticación de usuarios de n8n, pero solo son para OAuth, de Enterprise y en preview [4].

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

## 7. Puerta 3 (RLS): implementación y operación diaria

Esta sección convierte §5 y §6 en un sistema que funciona y se puede operar. Todo lo que aparece aquí se ha probado en **PostgreSQL 15.20 con pgvector 0.8.0** (la versión objetivo), y también en PostgreSQL 16 con pgvector 0.6. Ficheros del repositorio:

| Fichero | Para qué sirve |
|---|---|
| [`sql/dataset_registry_rls.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_rls.sql) | Registro, funciones auxiliares y políticas RLS (opción A) |
| [`sql/dataset_registry_ops.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_ops.sql) | Auditoría, sello de quién carga, roles auditor y mantenedor, matriz de accesos, comprobaciones de salud y kill switch |
| [`sql/tests/run_rls_tests.sh`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/tests/run_rls_tests.sh) | 21 comprobaciones automáticas; termina con error si falla alguna |

### 7.1 Cómo aplica PostgreSQL la RLS

```mermaid
flowchart TB
  Q["Consulta sobre kb.n8n_vectors"] --> S{"¿Superusuario o BYPASSRLS?"}
  S -- sí --> ALL["Todas las filas: sin filtro"]
  S -- no --> O{"¿Propietario de la tabla y sin FORCE?"}
  O -- sí --> ALL
  O -- no --> P{"¿Hay alguna política para esta operación<br/>y este rol?"}
  P -- no --> DENY["Denegación por defecto:<br/>ninguna fila, escrituras rechazadas"]
  P -- sí --> U["USING: qué filas existentes<br/>se pueden leer, modificar o borrar"]
  U --> W["WITH CHECK: qué filas nuevas<br/>se pueden escribir (INSERT, UPDATE)"]
  W --> R["Resultado"]
  classDef bad fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef ok fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef deny fill:#FAEEDA,stroke:#854F0B,color:#633806
  class ALL bad
  class DENY deny
  class U,W,R ok
```

Las reglas detrás del diagrama, según la documentación de PostgreSQL [7]:

- **Quién se salta la RLS:** los superusuarios y los roles con `BYPASSRLS` siempre. El propietario de la tabla también, salvo que la tabla tenga `FORCE ROW LEVEL SECURITY`.
- **Denegación por defecto:** con la RLS activada y sin ninguna política, no se ve ni se puede modificar ninguna fila.
- **Varias políticas:** las permisivas (las de por defecto) se combinan con `OR`; las restrictivas, con `AND`.
- **Lo que la RLS no cubre:** las operaciones sobre toda la tabla, como `TRUNCATE`. Las comprobaciones de integridad (claves primarias, restricciones únicas, claves foráneas) también se la saltan.
- **USING frente a WITH CHECK:** las filas que no cumplen `USING` se omiten sin error (`UPDATE 0`). Las filas nuevas que no cumplen `WITH CHECK` dan error. Si una política no tiene `WITH CHECK`, su `USING` comprueba también las filas que se escriben.

### 7.2 Roles y quién los usa

| Rol | Tipo | Lo usa | Qué ve |
|---|---|---|---|
| Admin de plataforma (p. ej. `<admin-role>`) | Login, propietario de `kb` | Equipo de plataforma, solo migraciones. **Nunca se configura en n8n** | Filtrado como todos (FORCE), salvo a través de los dos roles siguientes |
| `kb_auditor` | Grupo (NOLOGIN), lo crea el equipo de BBDD en PostgreSQL 15 | Comprobaciones de salud y revisiones de accesos | Todas las filas, solo lectura, mediante una política dirigida solo a este rol |
| `kb_maintainer` | Grupo (NOLOGIN), lo crea el equipo de BBDD en PostgreSQL 15 | Purga por retención, bajas, peticiones de borrado | Todas las filas, lectura y borrado |
| `rag_<proj>` | Grupo (NOLOGIN) | Propietario y principal en el registro | Míos + compartidos conmigo + públicos |
| `rag_<proj>_1`, `rag_<proj>_2` | Login, miembro de `rag_<proj>` | La credencial de n8n del proyecto (dos logins para rotar) | Lo mismo que su grupo |
| Rol del nodo (opción B, §9) | Login | Solo el nodo propio | Nada directamente: solo puede ejecutar dos funciones |

!!! warning "El login de operación, fuera de n8n"
    El login que es miembro de `kb_auditor` y `kb_maintainer` ve y puede borrar todas las filas. Se usa solo desde las herramientas de operación de la plataforma, nunca como credencial de n8n. La batería de pruebas comprueba que ningún rol de proyecto es miembro de ninguno de los dos.

### 7.3 Implementación paso a paso

1. **Comprobar que ningún rol de aplicación puede saltarse la RLS.** Esta consulta no debe devolver nada:

    ```sql
    SELECT rolname FROM pg_roles WHERE (rolsuper OR rolbypassrls) AND rolname LIKE 'rag\_%';
    ```

2. **Crear el registro** (`kb.datasets`, `kb.grants`). Propietario y clasificación son `NOT NULL`. Nadie recibe permiso de escritura directa en estas tablas.

3. **Crear las funciones auxiliares** (`kb.is_me`, `kb.visible`, `kb.owns`, `kb.grant_dataset`, `kb.revoke_dataset`):
    - `STABLE`, para que PostgreSQL las evalúe de forma eficiente dentro de las políticas.
    - `SECURITY DEFINER` cuando tienen que leer el registro en nombre de quien llama [12].
    - `SET search_path = kb, pg_temp` fijado en cada función definer, para que nadie pueda redirigirla a objetos con el mismo nombre en otro esquema.
    - Quien llama es `session_user`, porque dentro de una función definer `current_user` es el propietario de la función.

4. **Activar y forzar la RLS:**

    ```sql
    ALTER TABLE kb.n8n_vectors ENABLE ROW LEVEL SECURITY;
    ALTER TABLE kb.n8n_vectors FORCE ROW LEVEL SECURITY;   -- el propietario también se filtra
    ```

5. **Crear una política por operación [8]:**

    ```sql
    CREATE POLICY read_scoped  ON kb.n8n_vectors FOR SELECT USING      (kb.visible((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY write_owner  ON kb.n8n_vectors FOR INSERT WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY update_owner ON kb.n8n_vectors FOR UPDATE USING      (kb.owns((metadata ->> 'dataset_id')::uuid))
                                                             WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY delete_owner ON kb.n8n_vectors FOR DELETE USING      (kb.owns((metadata ->> 'dataset_id')::uuid));
    ```

    | Operación | Cláusula | Cuando no se cumple |
    |---|---|---|
    | SELECT | `USING` visible | La fila se oculta sin error |
    | INSERT | `WITH CHECK` owns | Error: *new row violates row-level security policy* |
    | UPDATE | `USING` owns + `WITH CHECK` owns | No se modifica (`UPDATE 0`), o da error si los nuevos valores sacan la fila de los datasets de quien llama |
    | DELETE | `USING` owns | No se borra (`DELETE 0`) |

6. **Dar los permisos.** La RLS funciona **por encima** de `GRANT`; un rol necesita las dos cosas [10]:
    - Roles de grupo de proyecto: `SELECT, INSERT, UPDATE, DELETE` sobre `kb.n8n_vectors`, `SELECT` sobre `kb.datasets` y `EXECUTE` sobre las funciones auxiliares.
    - **Nunca `TRUNCATE`**, porque la RLS no se le aplica [7].
    - Nunca escritura directa en `kb.datasets` ni `kb.grants`.

7. **Añadir los objetos de operación** (`dataset_registry_ops.sql`):
    - un trigger de auditoría en `datasets` y `grants`;
    - un trigger que sella `ingested_by` e `ingested_at` en cada fila de vectores;
    - los roles `kb_auditor` y `kb_maintainer` con sus políticas dirigidas. En PostgreSQL 15 los dos roles los crea el equipo de BBDD y da al admin de la plataforma `ADMIN OPTION` sobre ellos; las políticas y los permisos son nuestros;
    - la vista `kb.access_matrix`, creada con `security_invoker = true`. Sin eso, una vista comprueba las tablas con los permisos y las políticas de su **propietario** [28].

8. **Ejecutar la batería de pruebas** y dejarla en CI:

    ```bash
    PGHOST=<db-host> PGPORT=<port> DB=<usecase-db> ADMIN=<admin-role> \
    LOGIN_A=rag_a_1 GROUP_A=rag_a LOGIN_B=rag_b_1 GROUP_B=rag_b \
    ./run_rls_tests.sh
    ```

    Las 21 comprobaciones cubren:
    - carga: solo en datasets propios, nunca por encima del techo ni en datasets no registrados;
    - lectura: míos, concedidos y públicos, y nada más;
    - compartir: solo el propietario concede o retira, y el cambio vale en la siguiente consulta;
    - escritura: no se modifican ni borran filas de otros proyectos;
    - auditoría: el sello de quién carga y el rastro de concesiones y retiradas;
    - configuración: ningún rol se salta la RLS, `FORCE` está activado y los roles de proyecto no son auditores ni mantenedores.

    Probado en PostgreSQL 15.20 con pgvector 0.8.0: 21 de 21 superadas. También 21 de 21 en PostgreSQL 16. Al desactivar `FORCE` a propósito, la batería detectó el fallo.

### 7.4 Rendimiento

- **Indexar la clave del cruce:** un índice de expresión sobre `(metadata ->> 'dataset_id')`, además del índice HNSW sobre `embedding`.
- **Menos resultados que `k`:** el índice HNSW elige primero las filas más cercanas y la RLS filtra después (§5). Solución: búsqueda iterativa de pgvector 0.8+ (`SET hnsw.iterative_scan = relaxed_order`, disponible en PostgreSQL 15 con pgvector 0.8.0) o subir `hnsw.ef_search`.
- **Medir con el rol real:** hay que lanzar `EXPLAIN ANALYZE` conectado como login de proyecto, no como admin, para que entren las políticas.
- **Funciones auxiliares sencillas.** Si el número de datasets crece mucho, una opción para medir es calcular una sola vez por consulta los `dataset_id` visibles para quien llama (una función que los devuelve, dentro de una subconsulta escalar) y comparar con `= ANY (...)`. No está probado aquí.

### 7.5 Operación diaria

| Tarea | Quién | Cómo | Cuándo |
|---|---|---|---|
| Registrar un dataset | Equipo de plataforma, desde el intake | `INSERT` en `kb.datasets` con propietario, clasificación, ámbito `private`, fuente y retención (auditado) | Por dataset |
| Cargar datos | Flujos del proyecto | Nodo PGVector con el `dataset_id` en los metadatos; el sello de quién carga es automático | Continuo |
| Compartir con otro proyecto | Propietario de los datos | `kb.grant_dataset(dataset, grupo)`, desde un flujo de administración (más adelante, el nodo propio) | Bajo demanda |
| Retirar el acceso | Propietario de los datos | `kb.revoke_dataset(dataset, grupo)`; efectivo en la siguiente consulta | Bajo demanda |
| Publicar "para todos" | Lo pide el propietario y lo aprueba la plataforma | `UPDATE kb.datasets SET scope = 'public'` tras la aprobación (auditado) | Bajo demanda |
| Reclasificar | Propietario de los datos o Seguridad | `UPDATE kb.datasets SET classification_rank = …`; efecto inmediato | Bajo demanda |
| Cambiar el techo del entorno | Seguridad, por petición de cambio | Sustituir `kb.max_rank()` | Raro |
| Se va un propietario o un proyecto | Equipo de plataforma | Transferir `owner`, borrar sus concesiones y fijar retención; quitar a los logins su pertenencia al grupo | Baja |
| Purga por retención | Trabajo programado como `kb_maintainer` | Borrar los vectores por `dataset_id` y después la entrada del registro | Diaria o semanal |
| Petición de borrado de datos | Equipo de plataforma como `kb_maintainer` | Borrar por `dataset_id` o por `source` | Bajo demanda |
| Revisión de accesos | Propietarios de los datos + Seguridad | `kb.access_matrix`; reconfirmar las concesiones de más de 180 días | Trimestral |
| Comprobaciones de salud | Trabajo programado como `kb_auditor` | Consultas a–g de `dataset_registry_ops.sql`; alerta si alguna devuelve filas | Diaria |
| Monitorización | Equipo de plataforma | Alertas por errores repetidos de *row-level security policy* y *permission denied* en los logs de la base; vigilar consultas lentas | Continua |
| Gestión de cambios | Equipo de plataforma | Políticas y funciones como migraciones SQL versionadas en Git, revisadas por otra persona y aplicadas por el pipeline, con la batería de pruebas antes y después | Cada cambio |
| Restauración | Equipo de BBDD + plataforma | Los volcados incluyen políticas y funciones; ejecutar la batería de pruebas después de cada restauración | Por restauración |
| Sospecha de exposición | Plataforma + Seguridad | Retirar la concesión, poner el dataset en `private` o usar el **kill switch de datos**: sustituir `kb.max_rank()` por `-1`. Todo se oculta a la vez, el auditor lo sigue viendo y al restaurar la función vuelve todo | Incidente |

### 7.6 Errores típicos

| Error | Efecto | Cómo evitarlo |
|---|---|---|
| Olvidar `FORCE ROW LEVEL SECURITY` | El propietario de la tabla ve y cambia todo | Paso 4; prueba "FORCE RLS is on" |
| Una política sin `WITH CHECK` propio cuando lectura y escritura tienen reglas distintas | Los usuarios escriben filas en datasets que solo deberían leer | Políticas separadas por operación (paso 5); pruebas de carga |
| Un rol de aplicación con `BYPASSRLS` o superusuario | No se filtra nada | Paso 1; comprobación de salud f |
| `current_user` dentro de una función `SECURITY DEFINER` | Se evalúa como el propietario de la función y el filtro falla | Usar `session_user` |
| SQL libre cuando quien llama es una variable de sesión | Un usuario cambia la variable con un `SELECT` y lee filas de otras personas ([demostración](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/demo_session_variable_bypass.sql)) | Sin SQL libre; el login del nodo no tiene permisos sobre tablas (§7.7) |
| Funciones del nodo cuyo dueño es auditor o mantenedor | Heredan las políticas de ese rol y devuelven todas las filas | Un rol dueño aparte para las funciones (§7.7) |
| Funciones definer sin `search_path` fijado | Se pueden redirigir a objetos con el mismo nombre en otro sitio | `SET search_path = kb, pg_temp` |
| Escritura directa en `kb.datasets` o `kb.grants` | Un rol puede darse acceso a sí mismo | Solo mediante funciones que comprueban el propietario; prueba "cannot write grants directly" |
| Conceder `TRUNCATE` | Vacía la tabla sin pasar por la RLS [7] | No concederlo nunca |
| Vistas sin `security_invoker = true` | La vista usa los permisos y políticas de su propietario [28] | Crear las vistas con `security_invoker = true` |
| Roles de proyecto en `kb_auditor` o `kb_maintainer` | Ven o borran todo | Prueba "project roles are not auditors/maintainers" |
| Ignorar el filtrado posterior a HNSW | El agente recibe menos resultados de los pedidos | Búsqueda iterativa, `ef_search` (§7.4) |

### 7.7 Variante de la opción B

La estructura es la misma cuando quien llama es la persona (§6.5, §9):

- `kb.caller()` lee `app.user`, que las funciones del nodo fijan solo para la transacción en curso.
- Los principales son identificadores de usuario, no roles de la base.
- El login del nodo no tiene permisos sobre tablas y solo puede ejecutar `kb.search` y `kb.ingest`.
- Esas dos funciones pertenecen a su propio rol, creado por el equipo de base de datos, que **no** es miembro de `kb_auditor` ni de `kb_maintainer`.

El contrato probado está en [`kb_node_contract_option_b.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/custom-node-sketch/sql/kb_node_contract_option_b.sql).

## 8. Próximos pasos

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
| T11 | Un Editor del proyecto edita una credencial de base de datos del proyecto | Confirma si se puede cambiar y que los hosts no abiertos siguen inaccesibles |
| T12 | Rotación con dos logins bajo carga | Ninguna ejecución fallida |
| T13 | `run_rls_tests.sh` contra la base de validación | 21 de 21 superadas |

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
| Q8 | ¿Bolsa de roles creados de antemano (opción C) o función dispensadora (opción D)? | Equipo de BBDD |
| Q9 | ¿Hay un vault disponible para los secretos externos de n8n? ¿Qué periodo de rotación exige la política? | Seguridad, equipo de plataforma |

### Siguientes pasos sugeridos

1. Resolver las preguntas sobre el nodo propio y alinear etiquetas y origen de la identidad.
2. Prototipar registro + RLS (opción A) en validación y ejecutar T1–T10.
3. Decidir con Seguridad el modelo de quien llama (A o B) antes de dar de alta usuarios reales.

## 9. Anexo: construir un nodo propio para acceder de forma gobernada a Postgres/pgvector

Un nodo propio puede cerrar los huecos de §6: la credencial que viaja con un flujo compartido y la falta de filtrado por persona. Construir el nodo es lo fácil. Lo difícil es saber **quién** lo ejecuta: la lista oficial de variables integradas no tiene ninguna para el usuario actual o el que ejecuta el flujo [19].

```mermaid
flowchart TB
  Q{"¿Qué necesitas?"}
  Q -- "credenciales fuera de los proyectos de usuario,<br/>acceso por proyecto (opción A)" --> A1["Enfoque 1<br/>subflujo de plataforma como herramienta<br/>sin código propio"]
  Q -- "acceso por persona (opción B),<br/>usable desde cualquier flujo o agente" --> A2["Enfoque 2<br/>nodo programático<br/>con tipo de credencial propio"]
  A2 -- "solo si tiene que encajar en los huecos<br/>de vector store de los nodos de IA" --> A3["Enfoque 3<br/>sub-nodo de vector store"]
  classDef a fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef b fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef c fill:#FAEEDA,stroke:#854F0B,color:#633806
  class A1 a
  class A2 b
  class A3 c
```

### 9.1 Enfoque 1: subflujo de plataforma como herramienta (sin código propio)

**Cómo funciona**

1. El equipo de plataforma monta un flujo de "búsqueda de conocimiento" en un **proyecto de plataforma**. Ese flujo tiene la credencial de base de datos y la de embeddings, y ejecuta consultas fijas.
2. Los usuarios lo llaman desde sus agentes con *Call n8n Workflow Tool*, o desde flujos con *Execute Workflow*, pasando solo la pregunta.
3. La configuración del subflujo permite elegir qué otros flujos pueden llamarlo [26]. Con un subflujo gobernado por proyecto, que solo puedan llamar los flujos de ese proyecto, se mantiene el aislamiento de la opción A.

| Ventajas | Inconvenientes |
|---|---|
| Sin código ni reconstruir la imagen; se prototipa en días | El acceso es por proyecto (opción A); el subflujo no puede verificar qué persona lo llamó |
| La credencial de base de datos nunca está en un proyecto de usuario, así que no puede viajar con un flujo compartido | Un subflujo por proyecto que crear y mantener; se automatiza con el alta |
| Guardrails, registro y límites viven en un único sitio que controla la plataforma | Hay que probar la restricción de quién llama: la documentación no detalla sus opciones [26] |

### 9.2 Enfoque 2: nodo programático con tipo de credencial propio (núcleo recomendado)

**Construcción.** Se genera con la CLI oficial; la plantilla "Other" crea un nodo de **estilo programático** con total flexibilidad [20][21]. Hay un punto de partida probado en [`custom-node-sketch/`](https://github.com/jmonaste/rpa-code-guardian-agent/tree/main/docs/n8n-pgvector-rls-guide/custom-node-sketch). Compila contra `n8n-workflow` 2.44.2, y su contrato SQL se ha probado en PostgreSQL 15.20 con pgvector 0.8.0 (y en PostgreSQL 16).

**Reglas de diseño**

| Regla | Por qué |
|---|---|
| **Tipo de credencial propio** (p. ej. `governedPostgresApi`) | Los nodos piden credenciales por tipo. Los nodos Postgres y PGVector estándar no pueden usarla, así que a las tablas gobernadas solo se llega por este nodo |
| **Operaciones fijas, sin SQL libre**: *Buscar*, *Cargar* (más adelante *Listar mis datasets*, *Conceder*, *Retirar*) | Nada que inyectar ni que saltarse |
| **Rol de base de datos solo con `EXECUTE`** sobre `kb.search` y `kb.ingest`, sin permisos sobre tablas | Ni con la contraseña se pueden leer las tablas directamente |
| **Identidad fijada por transacción**: `set_config('app.user', user, true)` dentro de la función | La identidad desaparece al terminar la transacción, así que no pasa a la siguiente ejecución en una conexión reutilizada |
| **Identidad verificada** con un token firmado (§9.4), nunca un campo escrito a mano | El autor del flujo no puede hacerse pasar por otra persona |
| **TLS con verificación del certificado**, timeout de consulta y `k` limitado a 20 | Valores seguros que los usuarios no pueden desactivar |
| **Embeddings calculados dentro del nodo** a través del gateway compatible con OpenAI | El agente manda texto; el nodo controla el modelo y la dimensión |

**Contrato con la base de datos (probado):**

```sql
CREATE FUNCTION kb.search(p_user text, p_embedding vector, p_k int)
  RETURNS TABLE (text text, metadata jsonb, distance float8)
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, public, pg_temp AS $$
BEGIN
  PERFORM set_config('app.user', p_user, true);   -- solo esta transacción
  RETURN QUERY
    SELECT v.text, v.metadata, (v.embedding <=> p_embedding)::float8
    FROM kb.n8n_vectors v                         -- la RLS filtra por app.user
    ORDER BY v.embedding <=> p_embedding
    LIMIT least(p_k, 20);
END $$;
GRANT EXECUTE ON FUNCTION kb.search(text, vector, int) TO <node-login-role>;  -- y nada más
```

Resultado de la prueba: cada usuario ve sus filas y las públicas. Sin identidad, no devuelve nada. Cargar en el dataset de otro se rechaza. El rol del nodo recibe *permission denied* sobre la tabla, y `app.user` queda vacío después de la llamada.

**Núcleo del nodo (extracto del esqueleto):**

```typescript
const { payload } = await jwtVerify(token, jwks, { issuer, audience });  // firma, emisor, destinatario, caducidad
const user = String(payload.sub ?? '');
const embedding = await embed(text);                                      // llamada al gateway dentro del nodo
const res = await client.query(
  'SELECT text, metadata, distance FROM kb.search($1, $2::vector, $3)',   // fija y parametrizada
  [user, embedding, k],
);
```

**Uso como herramienta de un agente de IA.** Según fuentes de la comunidad, un nodo propio se puede usar como herramienta con `usableAsTool: true` en su descripción [23], y n8n tiene que arrancar con `N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE=true` [24]. No está en la documentación oficial, así que hay que comprobarlo en vuestra versión.

### 9.3 Enfoque 3: sub-nodo de vector store

El nodo expone un **vector store de LangChain** que encaja en los mismos huecos que PGVector (*Retrieve as Tool*, Vector Store Retriever). Por dentro extiende la clase `VectorStore` de LangChain y sobrescribe unos pocos métodos [22]. Esos métodos llaman a `kb.search` y `kb.ingest`, con el mismo contrato que el enfoque 2.

| Ventajas | Inconvenientes |
|---|---|
| Sustituye a PGVector en los patrones de RAG existentes | Depende de cómo conecta n8n sus sub-nodos de IA, que no es API pública: más frágil al actualizar n8n |
| Los usuarios mantienen la interfaz de vector store que ya conocen | Tiene que coincidir con la versión de LangChain que trae n8n |
| | La identidad tiene que llegar igualmente al sub-nodo (§9.4), lo que es más difícil desde un sub-nodo |

**Recomendación:** solo si el enfoque 2 como herramienta no basta.

### 9.4 Cómo obtener la identidad de la persona

| Origen | Valoración |
|---|---|
| Las tripas de n8n (campos de usuario no documentados en el contexto de ejecución) | Evitar: no está documentado [19] y puede romperse en cualquier actualización |
| Un campo que escribe o mapea el autor del flujo (p. ej. un email) | Inseguro: cualquiera puede poner el nombre de otro |
| El Chat Trigger de n8n con "n8n User Auth" | Autentica al usuario, pero las peticiones de la comunidad indican que los datos del usuario no llegan al flujo [25] |
| **Token firmado por el proveedor de identidad, verificado en el nodo** | **Recomendado**: el autor del flujo no puede falsificarlo |
| Ejecuciones programadas o por webhook sin persona | Una identidad de servicio declarada, con sus propias entradas en el registro |

```mermaid
sequenceDiagram
  participant U as Usuario
  participant P as Proxy SSO / IdP
  participant T as Disparador de n8n (formulario, webhook)
  participant N as Nodo Governed Knowledge
  participant D as PostgreSQL (kb)
  U->>P: abre el formulario / llama al endpoint
  P->>P: autentica al usuario
  P->>T: petición + token de identidad firmado
  T->>N: token mapeado al nodo
  N->>N: verifica firma, emisor, destinatario y caducidad
  N->>D: kb.search(usuario, embedding, k)
  D->>D: fija app.user en esta transacción, la RLS filtra
  D-->>N: solo las filas que este usuario puede ver
```

**Requisitos del token:** vida corta (minutos); se comprueban emisor y destinatario; las claves vienen del endpoint JWKS del IdP; el token nunca se registra ni se guarda en los datos de ejecución. El disparador tiene que estar detrás del proxy SSO, para que una petición sin token válido nunca llegue al flujo.

### 9.5 Entrega en un entorno restringido

1. **Código y build:** un repositorio Git con CI que construye el paquete y ejecuta sus pruebas.
2. **Dependencias:** `pg` y `jose` salen del mirror interno de npm.
3. **Imagen:** se extiende la imagen de n8n con el nodo compilado y se carga con `N8N_CUSTOM_EXTENSIONS`, desde una carpeta fuera de `/home/node/.n8n` para que el volumen de datos no la oculte [27]. El esqueleto incluye un `Dockerfile.example`.
4. **Gobierno:** se añade el nodo a la lista de nodos permitidos. En el pipeline, una regla: a las tablas gobernadas solo se llega por este nodo, y su tipo de credencial solo lo concede el equipo de plataforma.
5. **Actualizaciones:** se vuelve a compilar contra la versión de `n8n-workflow` de cada versión de n8n y se repiten las pruebas antes de promocionar.

### 9.6 Comparación y hoja de ruta

| | Enfoque 1: subflujo | Enfoque 2: nodo propio | Enfoque 3: sub-nodo de vector store |
|---|---|---|---|
| Quién llama | Proyecto (opción A) | Persona (opción B) o proyecto | Persona o proyecto |
| Código propio | Ninguno | Paquete pequeño en TypeScript | TypeScript + LangChain |
| Credencial en proyectos de usuario | No | No (tipo propio, lo concede la plataforma) | No |
| Fragilidad al actualizar n8n | Baja | Media | Alta |
| Tiempo hasta la primera versión | Días | 2–4 semanas | Más |

**Hoja de ruta:** el enfoque 1 ya, para validar la opción A con usuarios reales. Después el enfoque 2 con tokens verificados, cuando Seguridad acepte el origen de la identidad. El enfoque 3 solo si hace falta. Antes de empezar el enfoque 2, alinearse con el equipo que ya está construyendo un nodo Postgres propio.

## Referencias

Documentación oficial consultada el 2026-12-01 y el 2026-12-02. Las fuentes marcadas como *fuente de la comunidad* no son documentación oficial de n8n. El comportamiento de n8n puede variar entre versiones: compruébalo en la que uséis.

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
14. [n8n — Role types (RBAC)](https://docs.n8n.io/user-management/rbac/role-types/)
15. [n8n — Public API: credentials](https://docs.n8n.io/connect/n8n-api/credential)
16. [n8n — External secrets](https://docs.n8n.io/external-secrets/)
17. [PostgreSQL — Role membership](https://www.postgresql.org/docs/current/role-membership.html)
18. [PostgreSQL — ALTER ROLE](https://www.postgresql.org/docs/current/sql-alterrole.html)
19. [n8n — Built-in metadata variables](https://docs.n8n.io/build/code-in-n8n/use-built-in-shortcuts/n8n-metadata/)
20. [n8n — Using the n8n-node tool](https://docs.n8n.io/connect/create-nodes/build-your-node/using-the-n8n-node-tool)
21. [n8n — Tutorial: build a programmatic-style node](https://docs.n8n.io/connect/create-nodes/build-your-node/tutorial-build-a-programmatic-style-node)
22. [LangChain JS — Custom vector stores](https://js.langchain.com/docs/modules/data_connection/vectorstores/custom)
23. [Comunidad n8n — Custom AI tool (`usableAsTool`)](https://community.n8n.io/t/custom-ai-tool/81925) *(fuente de la comunidad)*
24. [n8n-nodes-mcp — README (`N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE`)](https://github.com/nerding-io/n8n-nodes-mcp) *(fuente de la comunidad)*
25. [Comunidad n8n — Getting authentication data from the Chat Trigger](https://community.n8n.io/t/getting-authentication-data-from-chat-trigger-node/194016) *(fuente de la comunidad)*
26. [n8n — Workflow settings](https://docs.n8n.io/workflows/settings/)
27. [n8n — Install private nodes](https://docs.n8n.io/connect/create-nodes/deploy-your-node/install-private-nodes)
28. [PostgreSQL — CREATE VIEW (`security_invoker`)](https://www.postgresql.org/docs/current/sql-createview.html)
