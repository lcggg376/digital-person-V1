import { expect, test } from 'bun:test';
import { createAdminDataProvider } from './dataProvider.js';

test('management list keeps the selected page, sort and resource filters', async () => {
  let requested;
  const row = { id: 'doc-4', display_name: '导入示例', status: 'ready' };
  const provider = createAdminDataProvider({
    fetchImpl: async (path) => {
      requested = new URL(path, 'http://127.0.0.1:3000');
      return Response.json({ items: [row], total: 41 });
    },
  });

  const result = await provider.getList('documents', {
    pagination: { page: 3, perPage: 10 },
    sort: { field: 'display_name', order: 'ASC' },
    filter: { status: 'ready', course: '示例课' },
  });

  expect(requested.pathname).toBe('/api/v1/admin/documents');
  expect(Object.fromEntries(requested.searchParams)).toEqual({
    page: '3', per_page: '10', sort: 'display_name', order: 'ASC',
    status: 'ready', course: '示例课',
  });
  expect(result).toEqual({ data: [row], total: 41 });
});

test('ingestion submits the file with its request key and returns the accepted task', async () => {
  let submission;
  const task = { id: 'ingest-1', type: 'knowledge_ingestion', status: 'queued' };
  const provider = createAdminDataProvider({
    fetchImpl: async (path, options) => {
      submission = { path, ...options };
      return Response.json(task, { status: 202 });
    },
  });
  const rawFile = new File(['# 测试资料'], 'guide.md', { type: 'text/markdown' });
  const result = await provider.create('jobs', {
    data: { type: 'knowledge_ingestion', file: { rawFile } },
    meta: { idempotencyKey: 'same-upload-key' },
  });

  expect(submission.path).toBe('/api/v1/admin/jobs/ingestion');
  expect(submission.headers['Idempotency-Key']).toBe('same-upload-key');
  expect(submission.headers['X-Admin-Request']).toBe('1');
  expect(submission.headers['Content-Type']).toBeUndefined();
  expect(submission.body.get('file').name).toBe('guide.md');
  expect(result).toEqual({ data: task });
});

test('selected records are fetched in bounded ID batches without truncating the selection', async () => {
  const ids = Array.from({ length: 124 }, (_, index) => `doc-${index}`);
  const sizes = [];
  const provider = createAdminDataProvider({
    fetchImpl: async (path) => {
      const url = new URL(path, 'http://127.0.0.1:3000');
      const requested = url.searchParams.get('ids').split(',');
      const limit = Number(url.searchParams.get('per_page') ?? 25);
      sizes.push(requested.length);
      return Response.json({ items: requested.slice(0, limit).map((id) => ({ id })), total: requested.length });
    },
  });

  expect((await provider.getMany('documents', { ids })).data.map(({ id }) => id)).toEqual(ids);
  expect(sizes).toEqual([100, 24]);
});

test('server field errors keep their status and only surface supported form paths', async () => {
  const provider = createAdminDataProvider({ fetchImpl: async () => Response.json({ error: {
    code: 'INVALID_REQUEST', message: '输入格式无效', field_errors: { name: '请输入主题名称', 'prototype.name': '忽略' },
    retryable: false,
  } }, { status: 422 }) });
  await expect(provider.create('learning-topics', {
    data: { document_id: 'doc-4', name: '' }, meta: { idempotencyKey: 'topic-key' },
  })).rejects.toMatchObject({
    message: '输入格式无效', status: 422, code: 'INVALID_REQUEST', body: {
      code: 'INVALID_REQUEST', retryable: false, errors: { name: '请输入主题名称' },
    },
  });
});

test('local history errors do not masquerade as an empty list or trigger a network transfer', async () => {
  const provider = createAdminDataProvider({
    fetchImpl: async () => { throw new Error('会话正文不应通过网络读取'); },
    conversations: {
      listConversations: async () => ({ error: { code: 'HISTORY_MIGRATION_REQUIRED', message: '请先在学习端升级' } }),
    },
  });
  await expect(provider.getList('conversations', { pagination: { page: 2, perPage: 20 } })).rejects.toMatchObject({
    status: 503, code: 'HISTORY_MIGRATION_REQUIRED', message: '请先在学习端升级',
  });
});

test('citation verification sends only stable source identities to the existing knowledge route', async () => {
  const anchor = {
    document_id: '5549a324-3726-4c64-813c-578585f4ca00',
    parse_version: '5549a324-3726-4c64-813c-578585f4ca01',
    block_id: '5549a324-3726-4c64-813c-578585f4ca02',
  };
  const provider = createAdminDataProvider({ fetchImpl: async (path, { method, body }) => {
    expect(path).toBe('/api/v1/knowledge/sources/status');
    expect(method).toBe('POST');
    expect(JSON.parse(body)).toEqual({ sources: [anchor] });
    return Response.json({ items: [{ ...anchor, status: 'deleted' }] });
  } });
  const result = await provider.getList('conversation-source-status', {
    filter: { anchors: [{ ...anchor, quote: 'private body', transcript: 'private conversation' }, anchor] },
  });
  expect(result.total).toBe(1);
  expect(result.data[0]).toMatchObject({ ...anchor, status: 'deleted' });
});

test('document metadata can clear optional classification without replacing omitted fields', async () => {
  const provider = createAdminDataProvider({ fetchImpl: async (path, { method, body }) => {
    expect(path).toBe('/api/v1/admin/documents/doc-4');
    expect(method).toBe('PATCH');
    expect(JSON.parse(body)).toEqual({ display_name: '导入示例', subject: '', course: '' });
    return Response.json({ id: 'doc-4', ...JSON.parse(body) });
  } });
  await provider.update('documents', { id: 'doc-4', data: { display_name: '导入示例', subject: null, course: '' } });
});
