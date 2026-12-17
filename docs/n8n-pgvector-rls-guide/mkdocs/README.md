# MkDocs page version

The content of the illustrated PDF guide as a single Markdown page, ready to copy into a **MkDocs (Material theme)** site:

| File | Language |
|---|---|
| [`n8n-pgvector-data-access.md`](n8n-pgvector-data-access.md) | English |
| [`n8n-pgvector-acceso-datos.md`](n8n-pgvector-acceso-datos.md) | Spanish |

Short versions, to prepare a design decision: [`n8n-data-access-options.md`](n8n-data-access-options.md) (English) and [`n8n-acceso-datos-opciones.md`](n8n-acceso-datos-opciones.md) (Spanish). Copy each one next to its full page, because they link to each other.

The two full pages have the same content and structure. The diagrams are inline Mermaid blocks, so the page has no image files.

## 1. Copy the page

Copy one or both files into your site's `docs/` folder and add them to `nav` if you use one:

```yaml
nav:
  - n8n + pgvector (EN): n8n-pgvector-data-access.md
  - n8n + pgvector (ES): n8n-pgvector-acceso-datos.md
```

## 2. Enable the extensions it uses

In `mkdocs.yml`:

```yaml
theme:
  name: material

markdown_extensions:
  - admonition            # !!! info / tip / warning / danger boxes
  - pymdownx.details
  - tables
  - pymdownx.superfences:
      custom_fences:
        - name: mermaid
          class: mermaid
          format: !!python/name:pymdownx.superfences.fence_code_format
```

## 3. Sites without internet access

By default, Material for MkDocs loads Mermaid from a public CDN **in the reader's browser**. If readers cannot reach the internet, the diagrams show as code.

To serve Mermaid from the site itself:

1. Get `mermaid.min.js` (npm package `mermaid`, file `dist/mermaid.min.js`) from an approved package mirror.
2. Put it in `docs/js/mermaid.min.js`.
3. Add it to `mkdocs.yml`:

```yaml
extra_javascript:
  - js/mermaid.min.js
```

Material uses the `mermaid` object already loaded on the page instead of fetching it. After deploying, check in the browser's network tab that no request goes to the CDN.

Material also loads its text fonts from Google Fonts by default. Without internet access, turn that off so the page uses the system fonts:

```yaml
theme:
  name: material
  font: false
```

## 4. Without the Material theme

On the default MkDocs theme, use the `mkdocs-mermaid2-plugin` for diagrams. Admonitions (`!!!`) need the `admonition` extension and render with basic styling.
