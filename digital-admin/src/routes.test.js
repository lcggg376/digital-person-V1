import { expect, test } from 'bun:test';
import { sourceReturnTarget } from './routes.js';

const list = '/admin/conversations?page=2&order=DESC';
const detail = '/admin/conversations/conversation%20id/show';

test('returning from a source opens its originating record when available', async () => {
  const result = await sourceReturnTarget(detail, [list], async (resource, params) => {
    expect(resource).toBe('conversations');
    expect(params).toEqual({ id: 'conversation id' });
    return { data: { id: params.id } };
  });
  expect(result).toEqual({ path: detail, trail: [list] });
});

test('returning from a source whose record disappeared restores the original list', async () => {
  const getOne = async () => { throw Object.assign(new Error(), { status: 404 }); };
  expect(await sourceReturnTarget(detail, ['/admin/', list], getOne)).toEqual({
    path: list, trail: ['/admin/'],
  });
  expect(await sourceReturnTarget(detail, [], getOne)).toEqual({
    path: '/admin/conversations', trail: [],
  });
});

test('a transient source lookup failure leaves the original record retryable', async () => {
  const getOne = async () => { throw Object.assign(new Error(), { status: 503 }); };
  expect(await sourceReturnTarget(detail, [list], getOne)).toEqual({ path: detail, trail: [list] });
});
