# Lista de nodos permitidos de n8n en OpenShift con un ConfigMap, paso a paso

Guía práctica para que una instancia de n8n en OpenShift cargue **solo los nodos aprobados en un registro de nodos**, y para que esa lista se mantenga al día sin editar a mano el fichero de valores de Helm cada vez que cambia el registro.

Vas a:

1. **Entender** cómo decide n8n qué nodos carga y qué pasa cuando la variable está mal escrita.
2. **Montar** una vez el ConfigMap con la lista y conectar n8n a él.
3. **Operar**: generar, revisar y aplicar un cambio del registro con un script y tres comandos.
4. **Automatizar** lo que quieras de ese ciclo, sin quitar la revisión humana.

> **OpenShift y Kubernetes.** OpenShift funciona sobre Kubernetes. Los objetos que usa esta guía (ConfigMap, Deployment, Role, RoleBinding, ServiceAccount) son objetos de Kubernetes que OpenShift usa tal cual, y `oc` acepta los mismos comandos que `kubectl` y algunos más. Lo propio de OpenShift está en el apartado 4.3. En un Kubernetes sin OpenShift, todo funciona cambiando `oc` por `kubectl` y «proyecto» por «namespace».

Versión en inglés: [GUIDE-EN.md](GUIDE-EN.md). Los marcadores `<...>` y los ficheros están en el [README](README.md).

> El comportamiento de n8n descrito en el capítulo 2 está leído del código fuente de n8n (rama `master`, diciembre de 2026): `packages/@n8n/config/src/configs/nodes.config.ts`, `packages/core/src/nodes-loader/` y `packages/cli/src/server.ts`. Los scripts tienen 27 pruebas automáticas. Los comandos `oc` y `helm` son estándar, pero **no se han ejecutado contra un clúster real**: pruébalo todo primero en un entorno de desarrollo.

---

## 1. El problema

Una instancia de n8n trae varios cientos de nodos. Cada uno es una forma de que entren o salgan datos o de actuar sobre un sistema. En una plataforma gobernada, solo deben estar disponibles los nodos revisados, y la lista de los aprobados vive en un **registro de nodos** (un fichero `registry.toml` en un repositorio).

La primera versión de la restricción suele hacerse así:

1. Alguien ejecuta un script que convierte el registro en una lista JSON.
2. Pega esa lista en el fichero de valores de Helm, en una variable de entorno.
3. Hace `helm upgrade`.

Funciona, pero cada cambio del registro repite los tres pasos a mano, la lista está mezclada con el resto de la configuración del chart y es fácil equivocarse al pegar. Esta guía separa la lista en un objeto propio, un **ConfigMap**, y convierte el ciclo en «generar → revisar → aplicar».

---

## 2. Cómo decide n8n qué nodos carga

n8n decide **al arrancar** qué tipos de nodo carga. Un nodo que no se carga no aparece en el panel del editor y los flujos que lo usan no se pueden ejecutar.

| Variable | Valor por defecto | Efecto |
|---|---|---|
| `NODES_INCLUDE` | `[]` (se cargan todos) | Lista de permitidos: solo se cargan estos tipos |
| `NODES_EXCLUDE` | `["n8n-nodes-base.executeCommand", "n8n-nodes-base.localFileTrigger"]` | Lista de bloqueados: estos tipos no se cargan |

### 2.1 Cosas que conviene saber

| # | Nota | Por qué importa |
|---|---|---|
| N1 | Las dos variables son **un array JSON en texto**. Si el valor no es JSON válido, o no es un array de textos, n8n lo **ignora sin avisar** y usa `[]`. No da error al arrancar ni escribe nada en el log. | Un `NODES_INCLUDE` mal escrito equivale a no tener lista: **se cargan todos los nodos**. Un `NODES_EXCLUDE` mal escrito quita los dos bloqueos por defecto. Por eso el script valida el JSON y la verificación compara lo que se ha cargado de verdad (paso 7). |
| N2 | Si un nodo está en las dos listas, **no se carga**: n8n aplica primero la de permitidos y después la de bloqueados. | Escribir `NODES_EXCLUDE` con su valor por defecto mantiene bloqueados los dos nodos peligrosos aunque alguien los apruebe por error. El script se niega a generar una lista que los incluya, para que el error se corrija en el registro. |
| N3 | Las variables usan el **tipo técnico**: `<paquete npm>.<nombre del nodo>`, por ejemplo `n8n-nodes-base.if` o `@n8n/n8n-nodes-langchain.agent`. No el nombre que se ve en el editor. | Un nombre mal escrito no da error: ese nodo simplemente no se carga. |
| N4 | Los disparadores son tipos aparte (`gmail` y `gmailTrigger`), y los nodos básicos también cuentan (If, Set, Merge, Schedule Trigger, Sticky Note...). | Si faltan los básicos, nadie puede montar un flujo. Tienen que estar en el registro. |
| N5 | Los nodos propios llevan el nombre de su paquete npm: el paquete `n8n-nodes-example` con el nodo `ticketReader` es `n8n-nodes-example.ticketReader`. | El registro usa el prefijo `CUSTOM.` y el script lo sustituye por el nombre del paquete. |
| N6 | En modo cola (*queue mode*), el pod principal y los *workers* cargan nodos por separado. | Las variables tienen que llegar a **todos** los Deployments de n8n. |
| N7 | n8n lee las variables **solo al arrancar**. | Cambiar la lista no cambia nada hasta que los pods se reinician. |
| N8 | El catálogo de nodos cargados está en `/types/nodes.json`, y esa ruta **exige haber iniciado sesión**. | Para comprobar la lista, abre esa URL en el navegador con tu sesión y guarda el fichero. |

> **Una advertencia sobre `NODES_INCLUDE`.** La documentación de n8n y los ejemplos de su configuración usan el tipo completo (`n8n-nodes-base.hackerNews`). En el código del cargador, la comparación de `NODES_INCLUDE` parece hacerse en algunos caminos con el nombre corto del nodo. En la práctica, una lista con tipos completos funciona (se probó a mano en una instancia 2.44.x), pero **compruébalo siempre en tu versión** con el paso 7: es la única forma de saber qué se ha cargado de verdad.

---

## 3. La solución: un ConfigMap generado del registro

Un **ConfigMap** es un objeto de OpenShift (en realidad, de Kubernetes) que guarda pares clave-valor. Un pod puede leer una variable de entorno de un ConfigMap en lugar de llevar el valor escrito en su definición. Así, el fichero de valores de Helm solo dice «lee `NODES_INCLUDE` del ConfigMap `n8n-node-allowlist`», y esa línea no cambia nunca más. La lista va en el ConfigMap, y el ConfigMap se genera del registro.

```mermaid
flowchart LR
  R["registry.toml<br/>repositorio del registro"] -->|"script<br/>registry_to_configmap.py"| F["k8s/n8n-node-allowlist.yaml<br/>repositorio de despliegue"]
  F -->|"merge request<br/>alguien revisa la diferencia"| M["rama principal"]
  M -->|"oc apply"| C[("ConfigMap<br/>n8n-node-allowlist")]
  C -->|"variables al arrancar<br/>(oc rollout restart)"| P1["pod principal"]
  C --> P2["workers"]
  H["values-&lt;env&gt;.yaml<br/>valueFrom: configMapKeyRef<br/>(no cambia)"] -.->|"helm upgrade<br/>solo una vez"| P1
  H -.-> P2
```

### 3.1 Qué gana y qué cuesta

| | Lista escrita en los valores de Helm | Lista en un ConfigMap |
|---|---|---|
| Cambiar la lista | Editar valores + `helm upgrade` | Generar + `oc apply` + reinicio |
| Fichero de valores | Cambia con cada versión del registro | No cambia |
| Diferencia en la revisión | Una línea larga con todo el JSON | Un nodo por línea: se ve qué entra y qué sale |
| Volver atrás | `helm rollback` | Revertir el commit y aplicarlo otra vez (capítulo 7) |
| Riesgo al aplicar | El `upgrade` vuelve a descargar la imagen | El reinicio también vuelve a descargarla (N11) |

### 3.2 Más cosas que conviene saber

| # | Nota | Por qué importa |
|---|---|---|
| N9 | **Helm no combina listas, las sustituye.** Si pones la lista en un segundo fichero de valores con su propio `extraEnv`, borras las demás variables del primero. | Es la razón principal para sacar la lista de los valores y no solo a otro fichero de valores. |
| N10 | El ConfigMap queda **fuera de Helm**: lo crea `oc apply`, no el chart. | `helm rollback` no lo revierte, y si un día el chart intenta crear un objeto con el mismo nombre, Helm fallará con «already exists». Usa un nombre que el chart no use. |
| N11 | Con la estrategia `RollingUpdate`, `oc rollout restart` crea pods nuevos **antes** de quitar los viejos. Si la imagen no se puede descargar (por ejemplo, porque el registro de imágenes bloquea una imagen cuyo análisis de vulnerabilidades está en error), los pods viejos siguen sirviendo. Con `Recreate`, los viejos se paran primero. | Reinicia siempre con `rollout restart`, nunca borrando pods. Mira la estrategia de cada Deployment (`oc get deploy <n8n-main> -o jsonpath='{.spec.strategy.type}'`): con `Recreate` el reinicio corta el servicio unos segundos, y si la imagen no baja, lo deja caído. Antes de reiniciar, revisa siempre el estado del análisis de la imagen. |
| N12 | `rollout restart` solo añade la anotación `kubectl.kubernetes.io/restartedAt` a la plantilla del pod. Helm 3 la conserva en el siguiente `upgrade`. | Es el único cambio que se hace fuera de Helm sobre un objeto del chart. Cualquier otro cambio en los Deployments se hace con Helm. |
| N13 | Con `configMapKeyRef` y `optional: false` (el valor por defecto), si el ConfigMap no existe, los pods nuevos no arrancan (`CreateContainerConfigError`). | Falla cerrado: sin lista no arranca nada. Crea el ConfigMap **antes** del `helm upgrade` que lo usa. |
| N14 | El script escribe el JSON con un nodo por línea. El salto de línea es un espacio en blanco válido en JSON. | La diferencia en Git es legible. El paso 7 confirma que n8n lo lee bien. |

---

## 4. Preparación

### 4.1 Qué necesitas

| # | Elemento | Notas |
|---|---|---|
| 1 | n8n desplegado con Helm en un proyecto de OpenShift 4 | Una versión que ya respete `NODES_INCLUDE` |
| 2 | El nombre del proyecto y de los Deployments de n8n | `<project>`, `<n8n-main>` y, en modo cola, `<n8n-worker>` (apartado 4.3) |
| 3 | Acceso al repositorio del registro (`registry.toml`) | Lectura; anota el commit que usas |
| 4 | El repositorio de despliegue (valores de Helm) | Donde vivirán el script y el ConfigMap |
| 5 | Python 3.11 o posterior | Solo la biblioteca estándar (`tomllib`) |
| 6 | El cliente `oc` con sesión iniciada (`oc login`) y `helm`, en tu equipo o en el terminal web de la consola (paso 3.1) | Rol `edit` o `admin` en el proyecto: crear un ConfigMap y reiniciar los Deployments |
| 7 | El nombre del paquete npm de vuestros nodos propios | `<custom-package>`, por ejemplo `n8n-nodes-example` |

### 4.2 Cómo es el registro

El script solo lee las entradas `[[node]]`. De cada una usa dos campos:

```toml
[[node]]
type = "CUSTOM.governedKnowledge"   # tipo técnico; CUSTOM. = paquete propio
status = "approved"                 # solo entran las aprobadas
component_kind = "node (custom)"    # solo para el resumen
```

El resto de campos (`allowed_actions`, `approved_by`, las tablas `[policy.*]` y `[[human_approval]]`) los usa la validación de flujos de la CI, no esta lista. Hay un ejemplo completo en [`examples/registry.example.toml`](examples/registry.example.toml).

### 4.3 Particularidades de OpenShift

| # | Tema | Qué cambia en OpenShift | Qué hacer |
|---|---|---|---|
| O1 | **Proyecto** | Un proyecto es un namespace de Kubernetes con permisos y cuotas propios. Todos los objetos de esta guía viven en el proyecto de n8n. | Al empezar, `oc project <project>`. Los comandos de la guía llevan además `-n <project>` para no depender del proyecto activo. |
| O2 | **Deployment o DeploymentConfig** | OpenShift tiene un objeto propio y antiguo, `DeploymentConfig`, obsoleto desde la versión 4.14. `oc rollout restart` no funciona con él. | Mira qué hay: `oc get deploy,dc -n <project>`. Con Helm lo normal son Deployments. Si fueran DeploymentConfigs, cambia `oc rollout restart deployment/<x>` por `oc rollout latest dc/<x>`. |
| O3 | **Usuario aleatorio en los pods** | Con la restricción de seguridad (SCC) `restricted-v2`, los contenedores se ejecutan con un usuario aleatorio, no con el de la imagen. | No afecta a las variables de entorno. Sí a las rutas con escritura del paso 4: usa `/tmp` o la carpeta de datos de n8n. |
| O4 | **Tokens de cuentas de servicio** | Desde OpenShift 4.16 ya no se crea un token permanente para cada cuenta de servicio. | Para la CI del nivel 3, un token temporal (`oc create token`) o un Secret de tipo `kubernetes.io/service-account-token` (apartado 8.2). Lo deciden los administradores del clúster. |
| O5 | **Registro de imágenes** | La imagen de n8n puede venir del registro integrado de OpenShift o de uno externo que analice vulnerabilidades y bloquee imágenes. | Antes de cada reinicio, mira el estado del análisis de la imagen (N11). |
| O6 | **Consola web** | Casi todo lo que hace la guía con `oc` se puede ver en la consola. | En la vista *Administrator*: *Workloads → ConfigMaps* para la lista y *Workloads → Deployments* para el reinicio y sus pods. Los nombres de los menús pueden cambiar entre versiones. |

---

## 5. Montaje inicial (una sola vez)

### Paso 1. Copiar los ficheros al repositorio de despliegue

Copia las carpetas `scripts/`, `tests/` y `examples/` de esta guía, tal como están, al repositorio de despliegue. Las pruebas buscan los scripts y los ejemplos por esas rutas relativas. Una estructura posible:

```text
repositorio-de-despliegue/
├── helm/
│   └── values-<env>.yaml
├── k8s/
│   └── n8n-node-allowlist.yaml      ← lo genera el script, se versiona
└── tools/node-allowlist/
    ├── scripts/
    │   ├── registry_to_configmap.py
    │   └── check_allowlist.py
    ├── tests/test_allowlist.py
    └── examples/                    ← registro y ConfigMap de ejemplo
```

Comprueba que las pruebas pasan en tu máquina:

```bash
python -m unittest discover -s tools/node-allowlist/tests -v
```

Tienen que salir 27 pruebas con `OK`.

### Paso 2. Generar el ConfigMap por primera vez

Descarga el `registry.toml` en el commit que quieras usar y ejecuta:

```bash
python tools/node-allowlist/scripts/registry_to_configmap.py <ruta>/registry.toml \
  --custom-package <custom-package> \
  --source-ref "registry@<commit>" \
  --output k8s/n8n-node-allowlist.yaml
```

En pantalla verás un resumen: cuántos tipos, cuántos de cada clase, qué entradas se saltan (las que no están aprobadas) y qué nodos entran (`+`) o salen (`-`). El fichero queda así (recortado):

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: n8n-node-allowlist
  annotations:
    node-allowlist/source-ref: "registry@<commit>"
    node-allowlist/registry-sha256: "…"
    node-allowlist/node-count: "12"
data:
  NODES_INCLUDE: |-
    [
      "@n8n/n8n-nodes-langchain.agent",
      "n8n-nodes-base.if",
      "n8n-nodes-example.governedKnowledge"
    ]
  NODES_EXCLUDE: |-
    [
      "n8n-nodes-base.executeCommand",
      "n8n-nodes-base.localFileTrigger"
    ]
```

El script **se niega a escribir** (código de salida 1) si:

| Comprobación | Por qué |
|---|---|
| Algún `type` no tiene la forma `<paquete>.<nodo>` | Un nombre mal escrito no se carga y nadie se entera (N3) |
| Un nodo aprobado está en `NODES_EXCLUDE` | n8n no lo cargaría (N2); hay que corregir el registro |
| No queda ningún nodo aprobado | Una lista vacía carga **todos** los nodos (N1) |
| Se quitan más de 5 nodos respecto al fichero anterior | Suele ser un registro cortado o mal fusionado. Si es intencionado, repite con `--allow-removals` |

Además, comprueba que el JSON que ha escrito se vuelve a leer igual, y escribe siempre el mismo contenido para el mismo registro, con saltos de línea LF.

Si necesitas tipos que no están en el registro, ponlos en un fichero de texto, uno por línea, y pásalo con `--extra`. Lo normal es que no haga falta: los nodos básicos deben estar en el registro.

### Paso 3. Comprobar que el chart acepta `valueFrom`

No todos los charts permiten leer una variable de un ConfigMap. Añade el bloque de [`helm/values-allowlist.snippet.yaml`](helm/values-allowlist.snippet.yaml) a tu fichero de valores, en la clave que use tu chart para variables extra. Quita de esa misma lista las entradas antiguas `NODES_INCLUDE` y `NODES_EXCLUDE` con `value:`.

```yaml
config:
  extraEnv:
    - name: NODES_INCLUDE
      valueFrom:
        configMapKeyRef:
          name: n8n-node-allowlist
          key: NODES_INCLUDE
    - name: NODES_EXCLUDE
      valueFrom:
        configMapKeyRef:
          name: n8n-node-allowlist
          key: NODES_EXCLUDE
```

Después renderiza el chart sin desplegar nada:

```bash
helm template n8n <chart> -f helm/values-<env>.yaml > rendered.yaml
```

Abre `rendered.yaml` y busca `NODES_INCLUDE`. Tiene que aparecer **en cada Deployment de n8n** (principal y workers) con este aspecto:

```yaml
        - name: NODES_INCLUDE
          valueFrom:
            configMapKeyRef:
              key: NODES_INCLUDE
              name: n8n-node-allowlist
```

| Lo que ves | Qué significa | Qué hacer |
|---|---|---|
| `valueFrom` en todos los Deployments | El chart copia la lista tal cual | Sigue al paso 4 |
| Falta en los workers | La clave solo llega al principal | Usa la clave de los workers (a menudo `worker.extraEnv`) o una clave común |
| `value: ""` o `value: null` | El chart solo admite pares `name` / `value` | Busca una clave tipo `extraEnvFrom` o `envFrom` con `configMapRef` (carga todas las claves del ConfigMap como variables). Si no existe, pide que se añada al chart |

Borra `rendered.yaml` al terminar.

#### Paso 3.1. Sin Helm en local: renderizar desde el terminal web de OpenShift

`helm template` no se conecta al clúster: junta el chart con el fichero de valores y escribe el resultado. Por eso da igual dónde se ejecute. Si en tu equipo solo tienes `oc`, usa el terminal web de la consola de OpenShift, que ya trae `helm`, y pásale los ficheros con un ConfigMap temporal.

| # | Qué necesitas | Notas |
|---|---|---|
| 1 | El terminal web de la consola | Lo añade el operador *Web Terminal*, que instalan los administradores del clúster. Se abre con el icono `>_` de la barra superior de la consola |
| 2 | `oc` en tu equipo, con sesión iniciada | Para crear el ConfigMap temporal. Los comandos de este paso son iguales en PowerShell y en bash |
| 3 | El chart | De un repositorio de Helm, de un registro OCI o de una carpeta del repositorio de despliegue |

**1. En tu equipo, sube los ficheros a un ConfigMap temporal.** Hazlo con el bloque `valueFrom` ya añadido al fichero de valores:

```bash
oc create configmap helm-render-input -n <project> --from-file=values.yaml=helm/values-<env>.yaml
```

Si el chart es una carpeta del repositorio, empaquétala y súbela en el mismo ConfigMap (`tar` viene incluido en Windows 10 y 11):

```bash
tar -czf n8n-chart.tgz -C <carpeta-que-contiene-el-chart> <carpeta-del-chart>
oc create configmap helm-render-input -n <project> --from-file=values.yaml=helm/values-<env>.yaml --from-file=chart.tgz=n8n-chart.tgz
```

Un ConfigMap admite hasta 1 MiB en total. Un chart empaquetado suele ocupar decenas de KB.

> **Si el fichero de valores lleva contraseñas o claves**, no lo metas en un ConfigMap: lo puede leer cualquiera que tenga lectura en el proyecto. Usa un Secret con las mismas opciones (`oc create secret generic helm-render-input …`) y, en el terminal, `oc extract secret/helm-render-input`.

**2. En la consola, abre el terminal web y recupera los ficheros.**

```bash
helm version
mkdir -p ~/render && cd ~/render
oc extract configmap/helm-render-input -n <project> --to=.
ls -l
```

`oc extract` escribe un fichero por clave del ConfigMap: `values.yaml` y, si lo subiste, `chart.tgz`.

**3. Renderiza.** Usa la misma versión del chart que hay desplegada: `helm list -n <project>` la muestra en la columna `CHART`.

```bash
# Chart de un repositorio de Helm
helm repo add <repo> <url-del-repositorio>
helm template n8n <repo>/<chart> --version <versión-del-chart> -f values.yaml > rendered.yaml

# Chart de un registro OCI
helm template n8n oci://<registro>/<ruta>/<chart> --version <versión-del-chart> -f values.yaml > rendered.yaml

# Chart empaquetado en el paso 1
helm template n8n ./chart.tgz -f values.yaml > rendered.yaml
```

**4. Revisa el resultado en el propio terminal.**

```bash
grep -nE '^kind:|^  name:|name: NODES_(INCLUDE|EXCLUDE)|configMapKeyRef' rendered.yaml
```

Sale el tipo y el nombre de cada objeto y, debajo de cada Deployment, las dos variables. En cada Deployment de n8n tienen que aparecer `NODES_INCLUDE` y `NODES_EXCLUDE`, cada una seguida de una línea `configMapKeyRef`. Para ver un bloque entero, `grep -n -A5 'name: NODES_INCLUDE' rendered.yaml`. Interpreta lo que veas con la tabla del paso 3.

**5. Limpia.**

```bash
rm -rf ~/render
oc delete configmap helm-render-input -n <project>
```

El segundo comando vale en el terminal web o en tu equipo. Si vas a hacer el `helm upgrade` del paso 6 desde el terminal web, deja el ConfigMap temporal hasta entonces.

| # | Conviene saber | Consecuencia |
|---|---|---|
| T1 | La carpeta personal del terminal web no se conserva: el terminal se cierra tras un rato sin uso | Si se cierra, repite el punto 2; los ficheros siguen en el ConfigMap |
| T2 | `helm template` no pregunta al clúster su versión de Kubernetes: usa una por defecto | Si el chart cambia según la versión, añade `--kube-version <versión>` (la muestra `oc version`) |
| T3 | El terminal web usa tu usuario de la consola, con tus permisos | Basta con poder crear y leer ConfigMaps en el proyecto |

### Paso 4. Revisar los flujos que dejarían de funcionar

Antes de aplicar una lista, mira qué flujos usan nodos que no están en ella. Exporta los flujos desde el pod principal:

```bash
oc exec deploy/<n8n-main> -- n8n export:workflow --all --output=/tmp/workflows.json
oc exec deploy/<n8n-main> -- cat /tmp/workflows.json > workflows.json
oc exec deploy/<n8n-main> -- rm /tmp/workflows.json
```

Y compáralos con la lista:

```bash
python tools/node-allowlist/scripts/check_allowlist.py \
  --configmap k8s/n8n-node-allowlist.yaml --workflows workflows.json
```

Cada línea es un flujo afectado, con su id, su nombre, si está activo y los nodos que le sobran:

```text
workflow 12 'Alta de tickets' (active) uses: n8n-nodes-base.ssh
```

Habla con los dueños de esos flujos antes de seguir. El fichero exportado no lleva los secretos de las credenciales, pero sí el contenido de los flujos: bórralo al terminar.

> El pod se ejecuta con un usuario aleatorio (O3). Si `/tmp` no tiene escritura, usa la carpeta de datos de n8n.

### Paso 5. Crear el ConfigMap en el clúster

Primero el ConfigMap, después Helm (N13):

```bash
oc project <project>
oc apply -f k8s/n8n-node-allowlist.yaml -n <project>
oc get configmap n8n-node-allowlist -n <project>
```

Crear el ConfigMap no cambia nada en n8n todavía: ningún pod lo lee. En la consola lo verás en *Workloads → ConfigMaps* (O6).

### Paso 6. Conectar n8n al ConfigMap con Helm

Este es el único `helm upgrade` del montaje. Antes:

1. **Mira la imagen** en el registro de imágenes: la etiqueta que usa el fichero de valores, el análisis de vulnerabilidades terminado sin error y sin vulnerabilidades críticas. Un `upgrade` crea pods nuevos y vuelve a descargarla.
2. **Anota la revisión actual**, por si hay que volver: `helm history n8n -n <project>`.

Después:

```bash
helm upgrade n8n <chart> -f helm/values-<env>.yaml -n <project>
oc rollout status deployment/<n8n-main> -n <project> --timeout=10m
oc rollout status deployment/<n8n-worker> -n <project> --timeout=10m
```

Sin Helm en tu equipo, ejecuta estos comandos en el terminal web, con los ficheros del paso 3.1: `-f values.yaml` y el mismo chart que usaste para renderizar.

Si los pods nuevos no arrancan, los viejos siguen sirviendo si el Deployment usa `RollingUpdate` (N11). Vuelve atrás con `helm rollback n8n <revisión-anterior> -n <project>` y mira la causa con `oc describe pod <pod>`.

Sube a Git el ConfigMap generado y el cambio del fichero de valores en el mismo commit, con el commit del registro en el mensaje.

### Paso 7. Verificar

Tres comprobaciones, de la más rápida a la más fiable:

**1. La variable llega al pod**, en el principal y en un worker. Primero, la definición: OpenShift dice de dónde sale cada variable.

```bash
oc set env deployment/<n8n-main> --list -n <project>
```

Tiene que aparecer `# NODES_INCLUDE from configmap n8n-node-allowlist, key NODES_INCLUDE`, y lo mismo con `NODES_EXCLUDE`. Repite con `<n8n-worker>`. Después, el valor que ve el pod en marcha:

```bash
oc exec deploy/<n8n-main> -n <project> -- printenv NODES_INCLUDE
oc exec deploy/<n8n-worker> -n <project> -- printenv NODES_INCLUDE
```

**2. n8n ha cargado exactamente la lista.** Abre `https://<n8n-host>/types/nodes.json` en el navegador con tu sesión iniciada, guarda la página como `nodes.json` y ejecuta:

```bash
python tools/node-allowlist/scripts/check_allowlist.py \
  --configmap k8s/n8n-node-allowlist.yaml --nodes-json nodes.json
```

| Mensaje | Qué significa |
|---|---|
| `0 finding(s)` | Lo cargado coincide con la lista |
| `not loaded (misspelt or package missing)` | Un tipo de la lista no existe en esta instancia: nombre mal escrito o paquete propio no instalado en la imagen |
| `loaded but not in the allowlist (filter not applied?)` | La lista no se está aplicando. Si salen cientos, n8n ha ignorado la variable (N1) |

Las variantes de herramienta que n8n genera para los agentes (`<nodo>Tool`) se aceptan si su nodo base está en la lista.

**3. En el editor:** el panel de nodos muestra solo los del registro, aparecen los nodos propios, un nodo que no está en la lista no se encuentra y un flujo de prueba se ejecuta de principio a fin. Guarda las capturas como evidencia.

---

## 6. Cuando cambia el registro

Una vez montado, cada cambio del registro es esto:

```mermaid
sequenceDiagram
  participant P as Persona de plataforma
  participant G as Repositorio de despliegue
  participant K as Clúster
  P->>P: 1. Descargar registry.toml (commit X)
  P->>G: 2. Generar el ConfigMap y abrir una merge request
  Note over G: 3. Revisión: un nodo por línea (+ / -)
  G->>G: 4. Fusionar
  P->>K: 5. oc apply + rollout restart
  P->>K: 6. Verificar (paso 7)
```

**1-2. Generar y proponer.**

```bash
git switch -c chore/node-allowlist-<commit>
python tools/node-allowlist/scripts/registry_to_configmap.py <ruta>/registry.toml \
  --custom-package <custom-package> --source-ref "registry@<commit>" \
  --output k8s/n8n-node-allowlist.yaml
git commit -m "chore: node allowlist from registry@<commit>" -- k8s/n8n-node-allowlist.yaml
```

Si el registro ha cambiado pero no en los nodos aprobados (por ejemplo, solo en las políticas), el script dice `no change` y no toca el fichero.

**3-4. Revisar y fusionar.** Quien revisa ve exactamente qué nodos entran y salen. Si sale alguno, repite el paso 4 del montaje para saber qué flujos se rompen.

**5. Aplicar.** Desde la rama principal ya actualizada:

```bash
oc diff -f k8s/n8n-node-allowlist.yaml -n <project>
oc apply -f k8s/n8n-node-allowlist.yaml -n <project>
oc rollout restart deployment/<n8n-main> deployment/<n8n-worker> -n <project>
oc rollout status deployment/<n8n-main> -n <project> --timeout=10m
oc rollout status deployment/<n8n-worker> -n <project> --timeout=10m
```

`oc diff` enseña lo que va a cambiar en el clúster y no aplica nada. Antes del reinicio, revisa la imagen como en el paso 6 (N11).

**6. Verificar** con el paso 7.

No hace falta Helm en ningún momento.

---

## 7. Volver atrás

| Situación | Qué hacer |
|---|---|
| Los pods nuevos no arrancan tras el reinicio | Mira los eventos en la consola (*Workloads → Deployments*, pestaña *Events*) o con `oc get events -n <project>`. Con `RollingUpdate`, los viejos siguen sirviendo. `oc rollout undo deployment/<n8n-main>` vuelve a la plantilla anterior, pero **los pods leerán el ConfigMap tal como está ahora**: si el problema es la lista, arregla la lista |
| La lista nueva rompe algo | `git revert` del commit del ConfigMap, `oc apply` y `rollout restart`. La historia de Git es la historia de la lista |
| Hay que volver al estado anterior al montaje | `helm rollback` a la revisión anotada en el paso 6. Los pods vuelven a leer la lista escrita en los valores (si la había). El ConfigMap se queda en el clúster sin que nadie lo use |

Nunca edites a mano (`oc edit`) un objeto que gestiona el chart. La única excepción es la anotación de `rollout restart` (N12).

---

## 8. Automatizar: tres niveles

El objetivo no es quitar a las personas, sino quitarles el trabajo mecánico. Cada nivel se apoya en el anterior, y puedes quedarte en cualquiera.

```mermaid
flowchart TB
  subgraph N1["Nivel 1 · la CI comprueba"]
    A1["Cada merge request:<br/>pruebas<br/>y --check"]
  end
  subgraph N2["Nivel 2 · la CI propone"]
    A2["Pipeline programado:<br/>genera y abre la merge request si hay cambios"]
  end
  subgraph N3["Nivel 3 · la CI aplica con un botón"]
    A3["Tras la fusión: trabajo manual<br/>oc apply + rollout restart + status"]
  end
  N1 --> N2 --> N3
  H1(["Persona: revisa y fusiona"]) -.-> N2
  H2(["Persona: pulsa ▶"]) -.-> N3
```

| Nivel | Qué hace la máquina | Qué hace la persona | Qué hace falta |
|---|---|---|---|
| 1 | En cada merge request, ejecuta las pruebas y comprueba con `--check` que el ConfigMap del repositorio es el que sale del registro | Genera, revisa y aplica | Lectura del repositorio del registro desde la CI |
| 2 | Cada noche (o al cambiar el registro) genera la lista y, si cambia, abre una merge request | Revisa y fusiona; aplica | Además, permiso de la CI para empujar una rama |
| 3 | Tras la fusión, deja preparado un trabajo manual que aplica y reinicia | Revisa, fusiona y pulsa ▶ | Además, una cuenta de servicio en el clúster con permisos mínimos |

Si tu equipo decidió que los nodos se habilitan a mano en cada despliegue, los niveles 2 y 3 lo siguen cumpliendo: la máquina prepara y una persona decide en dos puntos (fusionar y pulsar ▶).

### 8.1 El pipeline de ejemplo

[`ci/gitlab-ci.example.yml`](ci/gitlab-ci.example.yml) tiene los tres trabajos en sintaxis de GitLab CI. Lo importante:

- **El registro se descarga con un token de solo lectura** guardado como variable de CI enmascarada y protegida. Nunca va en el fichero ni en la URL del repositorio.
- **El nivel 2 abre la merge request con opciones de `git push`** (`-o merge_request.create`), sin llamar a la API.
- **El nivel 3 es `when: manual`** y usa `resource_group` para que no haya dos despliegues a la vez.
- **El `--check` del nivel 1 solo compara las listas.** Un cambio del registro que no toca los nodos no rompe las merge requests.

### 8.2 La cuenta de servicio del nivel 3

[`k8s/rbac-allowlist-deployer.yaml`](k8s/rbac-allowlist-deployer.yaml) define una cuenta de servicio que solo puede:

- leer y modificar el ConfigMap `n8n-node-allowlist` (no otros);
- reiniciar y seguir los dos Deployments de n8n (no otros);
- leer ReplicaSets y pods para que `rollout status` informe del progreso.

OpenShift (como Kubernetes) no permite limitar `create` por nombre, así que el ConfigMap lo crea una vez una persona con rol `admin` o `edit` en el proyecto (paso 5) y la cuenta solo lo modifica.

**El token de la CI.** Desde OpenShift 4.16 no hay token permanente automático (O4). Hay dos opciones:

| Opción | Cómo | A tener en cuenta |
|---|---|---|
| Token temporal | `oc create token n8n-allowlist-deployer -n <project> --duration=<tiempo>` | Caduca: hay que renovarlo en la variable de la CI. El clúster puede limitar la duración máxima |
| Token permanente | Un Secret de tipo `kubernetes.io/service-account-token` con la anotación `kubernetes.io/service-account.name: n8n-allowlist-deployer` (hay uno comentado en el YAML) | No caduca: si se filtra, sirve hasta que se borre el Secret |

El token va en una variable enmascarada y protegida de la CI, nunca en el repositorio. Quien tenga rol `admin` en el proyecto puede crear el Role y el RoleBinding, pero no puede dar permisos que no tenga. Esta cuenta y su token tienen que aprobarlos los responsables de seguridad y del clúster.

### 8.3 Otras formas de reiniciar

| Opción | Cómo funciona | Cuándo |
|---|---|---|
| `oc rollout restart` (esta guía) | Una persona o la CI reinicia tras `oc apply` | Siempre funciona; no necesita nada más en el clúster |
| Un operador tipo Reloader | Vigila el ConfigMap y reinicia los Deployments solos | Si el clúster ya lo tiene y está aprobado. Quita el control de cuándo se reinicia |
| ConfigMap con un hash en el nombre | Cada lista es un ConfigMap nuevo y el fichero de valores apunta al último | Obliga a pasar por Helm en cada cambio: es volver a la versión sin ConfigMap |

---

## 9. Problemas frecuentes

| Síntoma | Causa probable | Qué hacer |
|---|---|---|
| Aparecen todos los nodos | n8n ha ignorado `NODES_INCLUDE`: JSON no válido, variable vacía o que no llega al pod (N1) | `printenv` en el pod; regenera con el script; revisa el paso 3 |
| Falta un nodo propio | Nombre de paquete distinto del de `--custom-package`, o el paquete no está en la imagen | Busca el tipo real en `/types/nodes.json` |
| Los workers ejecutan nodos que el editor no muestra (o al revés) | La variable solo llega a uno de los Deployments (N6) | Paso 3: el `valueFrom` tiene que estar en todos |
| `CreateContainerConfigError` | El ConfigMap no existe o la clave está mal escrita (N13) | `oc get configmap n8n-node-allowlist`; revisa las claves |
| `oc rollout restart` dice que el recurso no existe o no se puede reiniciar | n8n está desplegado como `DeploymentConfig` (O2) | `oc rollout latest dc/<nombre>` |
| He cambiado el ConfigMap y no pasa nada | n8n solo lee las variables al arrancar (N7) | `oc rollout restart` |
| `ErrImagePull` o `ImagePullBackOff` tras el reinicio | El registro de imágenes bloquea la imagen (por ejemplo, un análisis en error) | Los pods viejos siguen sirviendo. Pide que se vuelva a analizar la imagen; no reinicies hasta entonces |
| `ERROR: … would be removed` | Se quitan más nodos de lo normal | Revisa el registro; si es correcto, `--allow-removals` |
| `ERROR: … blocked by NODES_EXCLUDE` | Se ha aprobado `executeCommand` o `localFileTrigger` | Corrige el registro |
| `helm upgrade` falla con «already exists» | El chart intenta crear un ConfigMap con el mismo nombre (N10) | Cambia el nombre con `--name` y en los valores |

---

## 10. Límites

| Límite | Consecuencia | Qué lo cubre |
|---|---|---|
| La lista funciona por nodo, no por operación | Todas las operaciones de un nodo aprobado están visibles, aunque el registro marque alguna como no permitida | La validación de flujos en la CI y los nodos propios recortados |
| Las integraciones que n8n genera a partir de una credencial van sobre el nodo HTTP Request | Si HTTP Request está en la lista, esas integraciones no se filtran | Decidir si HTTP Request entra; cubrirlo en la CI |
| La lista se aplica al arrancar | Entre el cambio del registro y el reinicio, la instancia va por detrás | `--check` en la CI y la anotación `source-ref` en el ConfigMap |
| El ConfigMap no es secreto | Cualquiera con lectura en el proyecto ve la lista | No es información sensible; no pongas nada más en él |

---

## 11. Referencias

1. [n8n — Variables de entorno de nodos](https://docs.n8n.io/deploy/host-n8n/configure-n8n/basic-configuration/use-environment-variables/nodes)
2. [n8n — Bloquear el acceso a nodos](https://docs.n8n.io/deploy/host-n8n/configure-n8n/security/block-specific-nodes)
3. [n8n — Código fuente: `nodes.config.ts`](https://github.com/n8n-io/n8n/blob/master/packages/%40n8n/config/src/configs/nodes.config.ts)
4. [n8n — Código fuente: `directory-loader.ts`](https://github.com/n8n-io/n8n/blob/master/packages/core/src/nodes-loader/directory-loader.ts)
5. [n8n — CLI: exportar flujos](https://docs.n8n.io/deploy/host-n8n/configure-n8n/use-the-command-line)
6. [OpenShift 4.18 — Deployments (y DeploymentConfigs obsoletos)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/building_applications/deployments)
7. [OpenShift 4.18 — Restricciones de seguridad (SCC)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/managing-pod-security-policies)
8. [OpenShift 4.18 — Cuentas de servicio y sus tokens](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/understanding-and-creating-service-accounts)
9. [OpenShift 4.18 — RBAC](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/using-rbac)
10. [OpenShift 4.18 — CLI `oc`](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/cli_tools/openshift-cli-oc)
11. [Kubernetes — ConfigMaps](https://kubernetes.io/docs/concepts/configuration/configmap/)
12. [Kubernetes — Definir variables de entorno desde un ConfigMap](https://kubernetes.io/docs/tasks/configure-pod-container/configure-pod-configmap/)
13. [Kubernetes — `kubectl rollout restart`](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_rollout/kubectl_rollout_restart/)
14. [Helm — `helm template`](https://helm.sh/docs/helm/helm_template/) y [`helm rollback`](https://helm.sh/docs/helm/helm_rollback/)
15. [GitLab — Opciones de `git push` para merge requests](https://docs.gitlab.com/topics/git/commit/)
16. [GitLab — `when: manual` y `resource_group`](https://docs.gitlab.com/ci/yaml/)
17. [OpenShift 4.18 — Terminal web](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/web_console/web-terminal): herramientas incluidas (`oc`, `helm`) y tiempo de inactividad

El comportamiento de n8n puede cambiar entre versiones: compruébalo en la tuya con el paso 7.
