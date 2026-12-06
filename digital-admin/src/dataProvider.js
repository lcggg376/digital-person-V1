import { anchorKey, sourceAnchor } from './routes.js';

const adminApi = '/api/v1/admin';
const knowledgeApi = '/api/v1/knowledge';

const segment = (value) => encodeURIComponent(String(value));

const updateMethods = {
  documents: 'PATCH',
  'learning-topics': 'PATCH',
  'organization-suggestions': 'PATCH',
  personality: 'PUT',
};

export function createAdminDataProvider({
  fetchImpl = fetch,
  conversations,
  ErrorType = Error,
} = {}) {
  function errorFor(status, detail = {}) {
    const code = detail.code ?? (status === 0 ? 'TRANSPORT_ERROR' : 'REQUEST_FAILED');
    const message = detail.message ?? (status === 0 ? '暂时无法连接本机服务' : `请求失败（${status}）`);
    const errors = Object.fromEntries(Object.entries(detail.field_errors ?? {}).filter(([path, reason]) => (
      typeof reason === 'string' && /^[A-Za-z_0-9.]+$/.test(path)
      && !path.split('.').some((part) => ['__proto__', 'constructor', 'prototype'].includes(part))
    )));
    const body = { code, retryable: detail.retryable ?? status === 0, errors };
    return Object.assign(new ErrorType(message, status, body), { status, code, body });
  }

  async function request(path, { method = 'GET', data, query, key, signal, api = adminApi } = {}) {
    const search = new URLSearchParams();
    for (const [name, value] of Object.entries(query ?? {})) {
      if (value !== null && value !== undefined && value !== '') search.set(name, String(value));
    }
    const headers = { Accept: 'application/json' };
    if (api === adminApi && !['GET', 'HEAD', 'OPTIONS'].includes(method)) {
      headers['X-Admin-Request'] = '1';
    }
    let body;
    if (data instanceof FormData) {
      body = data;
    } else if (data !== undefined) {
      headers['Content-Type'] = 'application/json';
      body = JSON.stringify(data);
    }
    if (key) headers['Idempotency-Key'] = key;

    let response;
    let content;
    try {
      const suffix = search.size ? `?${search}` : '';
      response = await fetchImpl(`${api}${path}${suffix}`, { method, headers, body, signal });
      content = response.status === 204 ? null : await response.json();
    } catch (error) {
      if (error.name === 'AbortError' && signal?.aborted) throw error;
      if (!response || response.ok) throw errorFor(0);
    }
    if (!response.ok) throw errorFor(response.status, content?.error);
    return content;
  }

  function listResult(body, listKey = 'items') {
    if (body?.error) throw errorFor(body.error.code === 'NOT_FOUND' ? 404 : 503, body.error);
    const data = body?.[listKey];
    if (!Array.isArray(data) || !Number.isInteger(body.total)) {
      throw errorFor(502, { message: '管理列表返回的数据格式无效' });
    }
    return { data, total: body.total };
  }

  async function citationStatuses(anchors, signal) {
    const valid = anchors.flatMap((source) => sourceAnchor(source) ?? []);
    const sources = [...new Map(valid.map((source) => [anchorKey(source), source])).values()];
    const data = [];
    for (let start = 0; start < sources.length; start += 100) {
      const batch = sources.slice(start, start + 100);
      const result = await request('/sources/status', { method: 'POST', data: { sources: batch }, signal, api: knowledgeApi });
      const statuses = new Map((result?.items ?? []).map((item) => [anchorKey(item), item.status]));
      for (const source of batch) {
        const id = anchorKey(source);
        data.push({ ...source, id, status: statuses.get(id) ?? 'unknown' });
      }
    }
    return { data, total: data.length };
  }

  async function getList(resource, { pagination, sort, filter, signal } = {}) {
    if (resource === 'conversation-source-status') return citationStatuses(filter?.anchors ?? [], signal);
    if (resource === 'conversations' || resource === 'conversation-turns') {
      const read = resource === 'conversations' ? conversations.listConversations : conversations.listTurns;
      return listResult(await read({
        page: pagination?.page ?? 1,
        perPage: pagination?.perPage ?? 20,
      }), 'data');
    }
    const { job_id: jobId, ...otherFilters } = filter ?? {};
    const path = resource === 'job-items' ? `/jobs/${segment(jobId)}/items` : `/${segment(resource)}`;
    return listResult(await request(path, {
      signal,
      query: {
        page: pagination?.page,
        per_page: pagination?.perPage,
        sort: sort?.field,
        order: sort?.order,
        ...(resource === 'job-items' ? otherFilters : filter),
      },
    }));
  }

  async function getOne(resource, { id, signal, meta }) {
    let data;
    if (resource === 'conversations' || resource === 'conversation-turns') {
      const read = resource === 'conversations' ? conversations.readConversation : conversations.readTurn;
      data = await read(String(id));
      if (data?.error) throw errorFor(data.error.code === 'NOT_FOUND' ? 404 : 503, data.error);
    } else if (['document-content', 'document-chapters'].includes(resource)) {
      const part = resource === 'document-content' ? 'content' : 'chapters';
      data = { ...await request(`/documents/${segment(id)}/${part}`, { query: meta, signal }), id };
    } else {
      data = await request(`/${segment(resource)}/${segment(id)}`, { signal });
    }
    if (!data || data.id == null) throw errorFor(404, { message: '记录不存在' });
    return { data };
  }

  async function getMany(resource, { ids, signal }) {
    if (ids.length === 0) return { data: [] };
    if (resource === 'conversations' || resource === 'conversation-turns') {
      const results = await Promise.all(ids.map((id) => getOne(resource, { id, signal })));
      return { data: results.map(({ data }) => data) };
    }
    const distinct = [...new Set(ids.map(String))];
    const records = new Map();
    for (let offset = 0; offset < distinct.length; offset += 100) {
      const batch = distinct.slice(offset, offset + 100);
      const result = await request(`/${segment(resource)}`, {
        query: { ids: batch.join(','), per_page: batch.length }, signal,
      });
      for (const record of listResult(result).data) records.set(String(record.id), record);
    }
    return { data: distinct.flatMap((id) => records.has(id) ? [records.get(id)] : []) };
  }

  const getManyReference = (resource, { target, id, filter, ...params }) => (
    getList(resource, { ...params, filter: { ...filter, [target]: id } })
  );

  function submitJob({ type, file, document_ids, modules, model_mode, tags, learning_status }, key) {
    switch (type) {
      case 'knowledge_ingestion': {
        const data = new FormData();
        data.set('file', file.rawFile ?? file);
        if (tags?.length) data.set('tags', JSON.stringify(tags));
        if (learning_status) data.set('learning_status', learning_status);
        return request('/jobs/ingestion', { method: 'POST', data, key });
      }
      case 'knowledge_rebuild':
        return request('/jobs/rebuild', { method: 'POST', data: { document_ids }, key });
      case 'overall_evaluation':
        return request('/jobs/evaluation', { method: 'POST', data: { modules, model_mode }, key });
      default:
        throw errorFor(422, { message: '请选择有效的任务类型' });
    }
  }

  async function create(resource, { data, meta }) {
    const key = meta?.idempotencyKey;
    let record;
    switch (resource) {
      case 'jobs':
        record = await submitJob(data, key);
        break;
      case 'learning-topics':
        record = await request('/learning-topics', { method: 'POST', data, key });
        break;
      case 'organization-jobs':
        record = await request('/organization-jobs', {
          method: 'POST', data: { ...data, request_id: key },
        });
        break;
      default:
        throw errorFor(405, { message: '此资源不支持新建' });
    }
    if (record?.id == null) throw errorFor(0, { message: '服务端已响应，但无法识别记录标识' });
    return { data: record };
  }

  async function update(resource, { id, data }) {
    const method = updateMethods[resource];
    if (!method) throw errorFor(405, { message: '此资源不支持编辑' });
    const path = `/${segment(resource)}/${segment(id)}`;
    const fields = ['subject', 'course', 'topic'];
    const payload = resource === 'documents' ? Object.fromEntries(Object.entries(data).map(([name, value]) => (
      [name, fields.includes(name) && value === null ? '' : value]
    ))) : data;
    const result = await request(path, { method, data: payload });
    return { data: result ?? { id, ...payload } };
  }

  async function remove(resource, { id, previousData }) {
    if (resource !== 'documents') throw errorFor(405, { message: '此资源不支持删除' });
    const record = await request(`/documents/${segment(id)}`, { method: 'DELETE' });
    return { data: { ...previousData, ...record, id } };
  }

  return {
    request,
    countLocalTurns: (since, until) => conversations.countTurns(since, until),
    retryIngestion: (id, key) => request(`/jobs/${segment(id)}/retry`, { method: 'POST', key }),
    retryCleanup: (id) => request(`/deletion-cleanups/${segment(id)}/retry`, { method: 'POST' }),
    stopOrganization: (id) => request(`/organization-jobs/${segment(id)}/stop`, { method: 'POST' }),
    getList,
    getOne,
    getMany,
    getManyReference,
    create,
    update,
    delete: remove,
    updateMany: async () => { throw errorFor(405, { message: '不支持批量编辑' }); },
    deleteMany: async () => { throw errorFor(405, { message: '不支持批量删除' }); },
    supportAbortSignal: true,
  };
}
