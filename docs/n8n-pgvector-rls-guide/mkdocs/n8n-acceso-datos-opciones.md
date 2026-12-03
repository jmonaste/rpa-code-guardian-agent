# Acceso a datos en n8n: requisitos, opciones y restricciones

Complemento corto de la [guía completa](n8n-pgvector-acceso-datos.md), pensado para preparar una decisión de diseño. Cubre archivos (S3), vectores (pgvector) y tablas (PostgreSQL).

!!! info "Estado"
    **Propuesta de diseño para discutir.** Ejemplo genérico, sin datos de ninguna organización. Objetivo: PostgreSQL 15. El último apartado dice qué se ha probado y qué no.

## 1. La propuesta en un dibujo

Todo lo que se lee o se guarda pasa por nodos aprobados. **Un único registro de permisos** decide quién ve qué en los tres tipos de almacenamiento.

```mermaid
flowchart TB
  P["<b>Persona</b><br/>ejecuta un flujo publicado"]
  C["<b>Flujo programado</b><br/>usa una identidad de servicio"]
  N["<b>Nodos aprobados de n8n</b><br/>S3 · pgvector · PostgreSQL<br/>sin SQL libre"]
  P -- "identidad verificada" --> N
  C --> N
  K{"<b>¿Clasificación<br/>permitida?</b>"}
  L["<b>Clasificación</b><br/>etiqueta del archivo o<br/>del dato de origen"]
  X["<b>Bloqueado</b><br/>demasiado alta, desconocida o ausente<br/>El intento queda registrado"]
  N -- "GUARDAR" --> K
  L --> K
  K -- "no" --> X
  R["<b>Registro de permisos</b><br/>propietario · clasificación<br/>privado · compartido · público"]
  K -- "sí" --> R
  N -- "LEER" --> R
  subgraph D["DATOS: cada persona ve solo lo permitido"]
    S["<b>S3</b><br/>archivos"]
    V["<b>pgvector</b><br/>textos para buscar"]
    T["<b>PostgreSQL</b><br/>tablas, memoria de chat"]
    S ~~~ V ~~~ T
  end
  R --> D
  classDef n fill:#DCE8F7,stroke:#1F5A99,color:#1F1F1F
  classDef r fill:#FFF3D6,stroke:#9A6A00,color:#1F1F1F
  classDef b fill:#FBE3E1,stroke:#B3261E,color:#1F1F1F
  class P,C,N,K,L,S,V,T n
  class R r
  class X b
```

## 2. Requisitos y cómo se cumple cada uno

| # | Requisito | Cómo se cumple |
|---|---|---|
| R1 | Compartir un flujo no comparte sus datos | Los permisos están en el registro, no en el flujo |
| R2 | Todo dato guardado tiene propietario y clasificación | Los dos son obligatorios en el registro. Lo que genera un flujo hereda la clasificación más alta de sus datos de origen |
| R3 | El acceso depende de quién **ejecuta** el flujo, no de quién lo construyó | Identidad verificada (apartado 3) |
| R4 | Los vectores de cada persona están separados | RLS en la tabla de vectores. pgvector no lo hace por sí solo |
| R5 | El propietario elige *privado*, *compartido con personas concretas* o *público* | Una fila por conjunto de datos y otra por cada permiso |
| R6 | En entornos restringidos no se comparten datos sensibles | Un **techo para compartir**, distinto del techo para guardar |

## 3. Formas de saber quién ejecuta el flujo

Es la decisión clave. n8n usa normalmente la credencial guardada en el flujo, así que la base de datos ve la identidad del autor o del proyecto, no la de quien ejecuta.

| Opción | Identidad que se ve | Sirve para | Límites |
|---|---|---|---|
| **A. Una credencial por proyecto** | Proyecto | Empezar ya, con el nodo PGVector estándar. Flujos programados | Todo el proyecto ve los mismos datos |
| **B. Nodo propio + token firmado del SSO** | Persona | Flujos publicados detrás del inicio de sesión único | Hace falta un proxy de SSO que pase el token |
| **C. Nodo propio + end-user credentials de n8n** | Persona | Reutilizar la cuenta OAuth corporativa de cada persona | Función de Enterprise, [en preview](https://docs.n8n.io/administer/manage-credentials/end-user-credentials). Los disparadores de webhook, formulario y chat necesitan la autenticación de usuarios de n8n |
| **D. Subflujo de la plataforma** | Proyecto | No programar nada | El subflujo no puede verificar a la persona |
| **E. Una credencial OAuth normal guardada en el flujo** | **El autor** | No recomendada | Los demás ejecutan como el autor. Comparar la credencial con el usuario de n8n lo evita, pero entonces los demás no pueden ejecutar el flujo |

**Recomendación:** un nodo propio para las personas (B o C, la que supere una prueba en tu entorno) y A para los flujos programados. Todas las opciones pueden usar el mismo registro.

!!! note "¿Y LangChain?"
    El nodo PGVector de n8n está hecho con LangChain. Permite filtrar por usuario al ejecutar, pero un filtro no es un permiso: quien edita el flujo puede quitarlo. La regla la tiene que aplicar la base de datos.

## 4. Restricciones que no se pueden saltar

1. **Sin SQL libre sobre datos gobernados.** Si RLS se fía de una variable de sesión, un usuario puede cambiarla con un simple `SELECT` y leer filas de otra persona. Bloquear `DROP` o `ALTER` no sirve. Ejecuta la [demostración de un minuto](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/demo_session_variable_bypass.sql).
2. **El login de base de datos del nodo propio no tiene permisos sobre tablas.** Solo puede ejecutar las funciones `search` e `ingest`.
3. **Los usuarios nunca reciben contraseñas de base de datos ni claves de S3.** Con ellas, los nodos estándar esquivarían los controles.
4. **S3 no tiene seguridad por filas.** El nodo de S3 debe consultar el registro antes de cada lectura, y el nodo estándar de S3 debe estar bloqueado para los buckets gobernados.
5. **Una clasificación desconocida o ausente se bloquea**, no se trata como «baja».
6. **Las tablas sin RLS las aprueba la plataforma.** Un interruptor que maneja el autor del flujo no es un control.
7. **La administración puede reasignar datos sin leerlos.** Leerlo todo es un rol aparte y auditado.
8. **Se comparten conjuntos de datos o documentos enteros, no filas sueltas.** Un documento puede convertirse en cientos de filas de vectores.

## 5. Detalles de PostgreSQL 15 y n8n

| Tema | Qué hay que saber |
|---|---|
| Roles | Los crea el equipo de base de datos. No pidas `CREATEROLE` en PostgreSQL 15 |
| Dueño de las funciones | Las funciones del nodo propio necesitan **su propio rol dueño**. Si el dueño es también auditor, la gente ve todas las filas |
| Nodo PGVector y tabla compartida | El nodo llega a ella por una vista en el esquema del proyecto, creada con `security_invoker = true` |
| Creación de tablas | El nodo ejecuta `CREATE TABLE IF NOT EXISTS`, así que su login necesita `CREATE` en el esquema. Desde n8n 2.45, *Skip Table Initialization* evita esa necesidad y las tablas sin gobernar |
| Colecciones de PGVector | Organizan los vectores. No son control de acceso |
| Fin de soporte | PostgreSQL 15 tiene soporte hasta noviembre de 2027 |

## 6. Decisiones que hay que tomar

| Decisión | Propuesta |
|---|---|
| Datos compartidos | Solo lectura para los invitados; edita el propietario |
| Visibilidad por defecto | Privado |
| Datos públicos | Solo con el nivel de clasificación más bajo |
| SQL libre | Desactivado sobre datos gobernados |
| Flujos programados | Una identidad de servicio declarada y auditada |
| Borrado | Primero se oculta y, tras un plazo fijo, se borra del todo, incluidos los fragmentos de texto y los vectores |
| Escritura rechazada por permisos | Un error visible, no «0 filas» |

## 7. Qué se ha probado y qué no

| Probado con datos ficticios (PostgreSQL 15, n8n 2.44 y 2.45) | Sin probar todavía |
|---|---|
| Registro, RLS y los tres niveles de visibilidad | Un SSO corporativo real |
| Nodo PGVector estándar a través de la vista (opción A) | End-user credentials de n8n (opción C) |
| Nodo propio con un token firmado simulado (opción B) | Lecturas de S3 a través del registro |
| Techo para compartir en entornos restringidos | Tablas normales y memoria de chat |
| El salto de RLS con la variable de sesión | Lectura de etiquetas de clasificación en archivos |

**Preguntas que hay que resolver primero**

1. ¿Cómo arranca la gente un flujo publicado: formulario, chat, webhook u otra aplicación?
2. ¿El proveedor de identidad entrega un token firmado que el nodo pueda verificar?
3. ¿Quién aprueba los datos públicos y las tablas sin RLS?
4. ¿Qué etiqueta de archivo equivale a cada nivel de clasificación?
