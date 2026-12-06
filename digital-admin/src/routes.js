export const resources = new Set([
  'dashboard', 'jobs', 'documents', 'learning-topics', 'organization-jobs',
  'organization-suggestions', 'deletion-cleanups', 'conversations',
  'learning-progress', 'learning-records', 'personality', 'companion-assets',
  'memories', 'memory-jobs', 'mood', 'runtime-health', 'runtime-turns',
  'audit-events', 'evaluation-reports', 'backups',
  'conversation-turns', 'questions', 'learning-plans', 'search-debug', 'external-materials',
]);

export const listPath = (resource) => `/admin/${resource}`;
export const recordPath = (resource, id) => `${listPath(resource)}/${encodeURIComponent(String(id))}/show`;
export const editPath = (resource, id) => `${listPath(resource)}/${encodeURIComponent(String(id))}`;

export function queryPath(path, params) {
  const entries = Object.entries(params).filter(([, value]) => value != null && value !== '');
  return entries.length ? `${path}?${new URLSearchParams(entries)}` : path;
}

export function listWithFilter(resource, filter) {
  return queryPath(listPath(resource), { filter: JSON.stringify(filter) });
}

export function returnPath(value, fallback) {
  if (typeof value !== 'string' || !value.startsWith('/admin/') || value.includes('\\')) return fallback;
  const parsed = new URL(value, 'https://admin.invalid');
  const [, , resource, ...rest] = parsed.pathname.split('/');
  if (parsed.origin !== 'https://admin.invalid' || rest.length > 2) return fallback;
  return resource === '' || resources.has(resource) ? `${parsed.pathname}${parsed.search}` : fallback;
}

export function withCurrent(state, location) {
  return { trail: state?.trail ? [...state.trail, `${location.pathname}${location.search}`] : [`${location.pathname}${location.search}`] };
}

export async function sourceReturnTarget(path, trail, getOne) {
  const [, resource, encodedId] = path.match(/^\/admin\/([^/]+)\/([^/]+)\/show(?:\?|$)/) ?? [];
  if (!encodedId || !resources.has(resource)) return { path, trail };
  try {
    await getOne(resource, { id: decodeURIComponent(encodedId) });
    return { path, trail };
  } catch (error) {
    if (error.status !== 404 && error.status !== 403) return { path, trail };
    const list = listPath(resource);
    const previous = returnPath(trail.at(-1), null);
    return previous?.split('?')[0] === list
      ? { path: previous, trail: trail.slice(0, -1) }
      : { path: list, trail };
  }
}

export function sourceAnchor(source, fallbackDocumentId) {
  const document_id = source.document_id ?? source.documentId ?? fallbackDocumentId;
  const parse_version = source.parse_version ?? source.parseVersion;
  const block_id = source.block_id ?? source.blockId;
  return document_id && parse_version && block_id ? { document_id, parse_version, block_id } : null;
}

export const anchorKey = ({ document_id, parse_version, block_id }) => `${document_id}:${parse_version}:${block_id}`;

export function sourcePath(source, fallbackDocumentId) {
  const anchor = sourceAnchor(source, fallbackDocumentId);
  if (!anchor) return null;
  return queryPath(recordPath('documents', anchor.document_id), { blockId: anchor.block_id, parseVersion: anchor.parse_version });
}
