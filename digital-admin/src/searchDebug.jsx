import { useEffect, useRef, useState } from 'react';
import { Alert, Box, Button, Chip, LinearProgress, Stack, TextField, Typography } from '@mui/material';
import { Title, useDataProvider } from 'react-admin';
import { Panel, SourceReference } from './workspace.jsx';

const verification = {
  available: '已通过',
  missing: '来源缺失',
  deleted: '资料已删除',
  not_ready: '资料尚未就绪',
  version_changed: '来源版本已变更',
  invalid_location: '原文位置或内容不匹配',
};

export function SearchDebug() {
  const provider = useDataProvider();
  const [query, setQuery] = useState('');
  const [submitted, setSubmitted] = useState('');
  const [items, setItems] = useState(null);
  const [error, setError] = useState(null);
  const [pending, setPending] = useState(false);
  const request = useRef(null);
  useEffect(() => () => request.current?.abort(), []);

  async function submit(event) {
    event.preventDefault();
    const terms = query.trim();
    if (!terms || pending) return;
    const controller = new AbortController();
    request.current = controller;
    setPending(true);
    setSubmitted(terms);
    setError(null);
    setItems(null);
    try {
      const result = await provider.request('/search/debug', {
        method: 'POST', data: { query: terms }, signal: controller.signal,
      });
      if (!controller.signal.aborted) setItems(result.items);
    } catch (failure) {
      if (!controller.signal.aborted) setError(failure);
    } finally {
      if (!controller.signal.aborted) setPending(false);
    }
  }

  return <Stack spacing={2}>
    <Title title="检索调试" />
    <Panel title="检索调试">
      <Stack component="form" onSubmit={submit} direction={{ xs: 'column', sm: 'row' }} spacing={1.5}>
        <TextField label="查询关键词或问题" value={query} onChange={(event) => setQuery(event.target.value)}
          fullWidth slotProps={{ htmlInput: { maxLength: 512 } }} />
        <Button type="submit" variant="contained" disabled={pending || !query.trim()} sx={{ minWidth: 96 }}>
          {pending ? '检索中' : '检索'}
        </Button>
      </Stack>
      {pending && <LinearProgress aria-label="正在查询知识索引" />}
      {error && <Alert severity="error">{error.message}</Alert>}
      {items?.length === 0 && <Alert severity="info">「{submitted}」没有命中可检索资料。</Alert>}
      {items?.length > 0 && <Typography aria-live="polite">「{submitted}」命中 {items.length} 个片段</Typography>}
    </Panel>
    {items?.map((hit) => <Panel key={hit.chunk_id} title={hit.display_name}>
      <Stack direction="row" spacing={1} useFlexGap flexWrap="wrap">
        <Chip label={`分数 ${Number(hit.score).toPrecision(6)}`} title={String(hit.score)} size="small" />
        <Typography color="text.secondary">{hit.chapter_path?.join(' / ') || hit.original_name}</Typography>
      </Stack>
      <Typography sx={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{hit.text}</Typography>
      <Box component="details">
        <summary>引用校验（{hit.citations.filter(({ status }) => status === 'available').length} / {hit.citations.length} 通过）</summary>
        <Stack spacing={1} sx={{ mt: 1 }}>
          {hit.citations.map((citation, index) => <Stack key={`${citation.block_id}:${citation.start_offset}:${index}`} spacing={0.5}>
            <Stack direction="row" spacing={1} alignItems="center">
              <Chip label={verification[citation.status] ?? '无法核对'} title={citation.status} size="small"
                color={citation.status === 'available' ? 'success' : 'warning'} />
              <SourceReference source={{ ...citation, available: citation.status === 'available' }} />
            </Stack>
            <Typography variant="body2" sx={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{citation.quote}</Typography>
          </Stack>)}
        </Stack>
      </Box>
    </Panel>)}
  </Stack>;
}
