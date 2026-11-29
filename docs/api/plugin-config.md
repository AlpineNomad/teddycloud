# Plugin config API

TeddyCloud plugins can persist one global JSON document per plugin. The files
live in TeddyCloud's configured config directory and are named
`plugin.<NAME>.json`.

## Plugin names

`NAME` is used literally and must:

- contain 1 to 64 characters;
- start and end with an ASCII letter or digit;
- contain only ASCII letters, digits, `.`, `_`, or `-`.

These rules keep the generated filename portable and prevent paths from
escaping the config directory. A mixed-case ID such as `TeddycloudKidsUI` is
valid. Do not create plugin IDs that differ only by case because they alias the
same file on case-insensitive filesystems.

## Load a config

```http
GET /api/plugins/config/NAME
```

On success, the response is the stored JSON with content type
`application/json`. A plugin without a saved config receives `404 Not Found`.

## Save a config

```http
POST /api/plugins/config/NAME
Content-Type: application/json

{"itemsPerPage":12,"language":"de"}
```

The body may contain any valid JSON value and may be at most 16 KiB. TeddyCloud
validates the complete document before replacing the previous config. Requests
must include `Content-Length`; chunked request bodies are rejected. Browser
`fetch()` provides the length automatically for the string body shown below. A
successful request returns `200 OK` with the body `OK`.

Invalid plugin names, invalid or empty JSON, and documents over the size limit
return `400 Bad Request`. A failed write returns `500 Internal Server Error`.
TeddyCloud validates and writes a temporary file before attempting to replace
the previous config.

## Browser example

```js
const pluginId = "TeddycloudKidsUI";
const endpoint = `/api/plugins/config/${pluginId}`;

async function loadConfig(defaults = {}) {
  const response = await fetch(endpoint);
  if (response.status === 404) return defaults;
  if (!response.ok) throw new Error(await response.text());
  return response.json();
}

async function saveConfig(config) {
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(config),
  });
  if (!response.ok) throw new Error(await response.text());
}
```

Plugin configs are global to the TeddyCloud installation rather than scoped to
a browser or Toniebox. Plugins run in the same web origin, so the API does not
isolate one plugin's config from another plugin. It follows the same access
model as the existing web settings API. Do not store passwords, access tokens,
or other secrets in plugin config files.
