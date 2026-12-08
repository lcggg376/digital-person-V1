import { useEffect, useRef, useState } from 'react';
import {
  Alert, Box, Button, Card, CardContent, Chip, LinearProgress, Stack, Tooltip, Typography,
} from '@mui/material';
import {
  DataTable, List, RecordContextProvider, Title, TopToolbar, useDataProvider, useGetOne,
  useListContext,
} from 'react-admin';
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom';
import { listPath, recordPath, returnPath, sourcePath, sourceReturnTarget, withCurrent } from './routes.js';

export const statusLabels = {
  available: '可用', queued: '排队中', running: '运行中', ready: '可检索',
  succeeded: '成功', partially_succeeded: '部分成功', failed: '失败', cancelled: '已取消',
  completed: '已完成', stopped: '已停止', pending: '待处理', accepted: '已确认',
  rejected: '已拒绝', interrupted: '已中断', healthy: '正常', ok: '正常',
  unavailable: '不可用', unconfigured: '未配置', degraded: '异常',
  deleted: '已删除', missing: '缺失', mismatch: '版本不匹配',
  working: '处理中', done: '已完成', unknown: '待确认', processing: '处理中',
  streaming: '生成中', waiting: '等待中', active: '进行中', finished: '已完成',
  recorded: '已记录', expired: '已过期', skipped: '已跳过', not_run: '未执行',
};

const statusColors = {
  available: 'success', ready: 'success', completed: 'success', succeeded: 'success', accepted: 'success',
  running: 'info', partially_succeeded: 'warning', interrupted: 'warning',
  failed: 'error', rejected: 'error', unavailable: 'error', deleted: 'warning',
};

export function Status({ value }) {
  if (value == null || value === '') return '—';
  return <Tooltip title={String(value)}><Chip size="small" variant="outlined" color={statusColors[value] ?? 'default'} label={statusLabels[value] ?? '其他状态'} /></Tooltip>;
}

export const enumLabels = {
  ...statusLabels,
  markdown: 'Markdown', html: 'HTML', pdf: 'PDF', docx: 'Word',
  not_started: '没学', in_progress: '在学', assessment: '考核', study: '学习',
  chat: '闲聊', text: '文字', voice: '语音', document_qa: '资料问答', self_study: '自学追问',
  whole_document: '整份资料', guided: '引导学习', study_intro: '学习开场', review: '复习',
  quote: '用户原话', preference: '学习偏好', feeling: '学习感受',
  manual: '人工维护', agent: '智能体生成', model: '角色模型', motion: '动作', expression: '表情',
  controlled: '受控模式', real: '真实模式', legacy: '既有记录',
  answered: '已回答', partial: '部分回答', insufficient_evidence: '依据不足', clarification: '待澄清',
  mastered: '已掌握', partially_mastered: '部分掌握', not_mastered: '未掌握',
  correct: '正确', partially_correct: '部分正确', incorrect: '不正确',
  knowledge_ingestion: '资料入库', knowledge_rebuild: '重建索引', overall_evaluation: '整体评测',
};

export function EnumValue({ value, labels = enumLabels }) {
  if (value == null || value === '') return '—';
  return <Tooltip title={String(value)}><Box component="span">{labels[value] ?? '其他'}</Box></Tooltip>;
}

export function TextValue({ value }) {
  if (value == null || value === '') return '—';
  if (typeof value === 'boolean') return value ? '是' : '否';
  if (typeof value !== 'object') return Object.hasOwn(enumLabels, value) ? <EnumValue value={value} /> : String(value);
  if (Array.isArray(value) && value.length === 0) return '—';
  if (Array.isArray(value) && value.every((item) => typeof item !== 'object')) return value.join('、');
  return (
    <Box component="details">
      <summary>查看明细</summary>
      <Box component="pre" sx={{ overflowX: 'auto', whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>
        {JSON.stringify(value, null, 2)}
      </Box>
    </Box>
  );
}

export function Readout({ record, fields }) {
  return (
    <Box component="dl" sx={{ m: 0, display: 'grid', columnGap: 3, rowGap: { xs: 0.5, sm: 0 }, gridTemplateColumns: { xs: '1fr', sm: 'minmax(120px, 1fr) 3fr' } }}>
      {fields.map(({ source, label, render }) => (
        <Definition key={source} label={label} value={render ? render(record) : <TextValue value={record[source]} />} />
      ))}
    </Box>
  );
}

function Definition({ label, value }) {
  return (
    <>
      <Typography component="dt" variant="body2" color="text.secondary" sx={{ pt: { xs: 1.5, sm: 1.5 }, pb: { sm: 1.5 }, fontWeight: 600 }}>{label}</Typography>
      <Box component="dd" sx={{ m: 0, pt: { sm: 1.5 }, pb: 1.5, overflowWrap: 'anywhere', whiteSpace: 'pre-wrap', borderBottom: '1px solid', borderColor: 'divider', lineHeight: 1.65 }}>{value}</Box>
    </>
  );
}

export const field = (source, label, render, disableSort = false) => ({ source, label, render, disableSort });
export const statusField = (source = 'status', label = '状态') => field(source, label, (record) => <Status value={record[source]} />);

export function SourceButton({ to, children, ...props }) {
  const location = useLocation();
  return <Button component={Link} to={to} state={withCurrent(location.state, location)} {...props}>{children}</Button>;
}

export function BackButton({ fallback, label = '返回' }) {
  const location = useLocation();
  const navigate = useNavigate();
  const provider = useDataProvider();
  const request = useRef(null);
  const [checkingLocation, setCheckingLocation] = useState(null);
  useEffect(() => () => request.current?.abort(), [location.key]);
  const trail = Array.isArray(location.state?.trail) ? location.state.trail : [];
  const source = returnPath(trail.at(-1), null);
  const previous = trail.slice(0, -1);
  const search = new URLSearchParams(location.search);
  if (source && location.pathname.startsWith('/admin/documents/') && search.has('blockId') && search.has('parseVersion')) {
    const openSource = async (event) => {
      if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      request.current?.abort();
      const controller = new AbortController();
      request.current = controller;
      setCheckingLocation(location.key);
      try {
        const target = await sourceReturnTarget(source, previous, (resource, params) => (
          provider.getOne(resource, { ...params, signal: controller.signal })
        ));
        if (!controller.signal.aborted) navigate(target.path, { state: { trail: target.trail } });
      } finally {
        if (!controller.signal.aborted) setCheckingLocation(null);
      }
    };
    return <Button component={Link} to={source} state={{ trail: previous }}
      disabled={checkingLocation === location.key} onClick={openSource}>{label}</Button>;
  }
  return <Button component={Link} to={source ?? fallback} state={{ trail: previous }}>{label}</Button>;
}

export function SourceReference({ source, fallbackDocumentId, label = '查看原文' }) {
  if (source.available === false || ['deleted', 'missing', 'unavailable', 'mismatch', 'stale'].includes(source.status)) {
    return <Chip label="来源已失效" size="small" variant="outlined" />;
  }
  const path = sourcePath(source, fallbackDocumentId);
  return path ? <SourceButton to={path} size="small">{label}</SourceButton> : <Typography variant="body2">原文位置不可用</Typography>;
}

export function ReadProblem({ error, onRetry, hasData = false, lastUpdated }) {
  const localCode = error?.code ?? error?.body?.code;
  const visitLearning = ['HISTORY_NOT_INITIALIZED', 'HISTORY_MIGRATION_REQUIRED'].includes(localCode);
  const retry = error?.status !== 404 && error?.status !== 403;
  return (
    <Alert severity={hasData ? 'warning' : 'error'} action={retry && <Button color="inherit" onClick={onRetry}>重试读取</Button>}>
      {error?.status === 404 ? '记录不存在或已失效' : error?.message ?? '暂时无法读取'}
      {hasData && lastUpdated > 0 && `。已显示上次读取的结果（${new Date(lastUpdated).toLocaleTimeString('zh-CN')}）`}
      {visitLearning && <Button component="a" href="/" size="small">打开学习端</Button>}
    </Alert>
  );
}

function TableValue({ record, source }) {
  const value = record[source];
  if (typeof value === 'string' && /(?:_at|At)$/.test(source) && /^\d{4}-\d{2}-\d{2}T/.test(value)) {
    const date = new Date(value);
    if (!Number.isNaN(date.getTime())) {
      return <Tooltip title={value}><Box component="time" dateTime={value} sx={{ color: 'text.secondary', whiteSpace: 'nowrap', fontVariantNumeric: 'tabular-nums' }}>{new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', dateStyle: 'medium', timeStyle: 'short' }).format(date)}</Box></Tooltip>;
    }
  }
  if (source === 'phase' && value != null && Object.hasOwn(enumLabels, value)) {
    return <Chip size="small" label={enumLabels[value]} sx={{ bgcolor: value === 'not_started' ? '#f1f5fa' : '#e7f0fc', color: value === 'not_started' ? '#536984' : '#2958b8', fontWeight: 600 }} />;
  }
  return <TextValue value={value} />;
}

export function RecordTable({ fields, resource, onRowClick = undefined }) {
  const { data, error, filterValues, isPending, page, perPage, refetch, setFilters, setPage, total } = useListContext();
  const location = useLocation();
  const navigate = useNavigate();
  const lastReadAt = useRef(0);
  useEffect(() => {
    if (total > 0 && page > Math.ceil(total / perPage)) setPage(Math.ceil(total / perPage));
  }, [page, perPage, setPage, total]);
  useEffect(() => { if (data && !error) lastReadAt.current = Date.now(); }, [data, error]);

  if (isPending) return <LinearProgress aria-label="正在加载列表" />;
  const filtered = Object.values(filterValues ?? {}).some((value) => value != null && value !== '');
  return (
    <Stack spacing={1}>
      {error && <ReadProblem error={error} onRetry={refetch} hasData={Array.isArray(data) && lastReadAt.current > 0} lastUpdated={lastReadAt.current} />}
      {total === 0 && !error && (
        <Alert severity="info" action={filtered && <Button color="inherit" onClick={() => setFilters({})}>清除筛选</Button>}>
          {filtered ? '无匹配结果' : '暂无记录'}
        </Alert>
      )}
      {Boolean(data?.length) && (
        <DataTable
          bulkActionButtons={false}
          sx={{
            '& .MuiTable-root': { minWidth: 680 },
            '& .MuiTableCell-head': { backgroundColor: '#f3f7fd', color: '#536984', fontSize: '0.8rem', fontWeight: 700, borderBottom: '1px solid #d7e3f2', py: 1.8, whiteSpace: 'nowrap' },
            '& .MuiTableCell-body': { borderBottom: '1px solid #e8eff8', py: 2.1, color: '#172d4d', fontSize: '0.9rem' },
            '& .MuiTableRow-root:last-of-type .MuiTableCell-body': { borderBottom: 0 },
            '& .MuiTableBody-root .MuiTableRow-root:hover': { backgroundColor: '#f2f7fe' },
            '& .MuiTableCell-body:first-of-type': { fontWeight: 600 },
          }}
          rowClick={(id, _, record) => {
            if (onRowClick) return onRowClick(id, record);
            navigate(recordPath(resource, id), { state: withCurrent(location.state, location) });
            return false;
          }}
        >
          {fields.map(({ source, label, render, disableSort }) => (
            <DataTable.Col key={source} source={source} label={label} disableSort={disableSort}
              render={render ?? ((record) => <TableValue record={record} source={source} />)} />
          ))}
        </DataTable>
      )}
    </Stack>
  );
}

export function ResourceList({ resource, title, fields, filters, actions, sort, children, queryOptions }) {
  return (
    <Stack spacing={2.5} sx={{ pt: { xs: 1, md: 2 }, pb: 3, minWidth: 0 }}>
      <Box>
        <Typography component="p" variant="overline" color="primary.main" fontWeight={700} sx={{ letterSpacing: '0.12em', lineHeight: 1.5 }}>WORKSPACE / 管理工作区</Typography>
        <Typography component="h1" variant="h4" fontWeight={700} sx={{ mt: 0.5, letterSpacing: '-0.03em' }}>{title}</Typography>
        <Typography variant="body2" color="text.secondary" sx={{ mt: 1 }}>查看记录并选择条目了解详情</Typography>
      </Box>
      <List resource={resource} title={title} exporter={false} actions={actions ?? false} filters={filters}
        sort={sort ?? { field: 'id', order: 'ASC' }} queryOptions={{ retry: false, placeholderData: undefined, onError: undefined, ...queryOptions }}
        sx={{ '& .RaList-content': { border: '1px solid #d7e3f2', borderRadius: 2, boxShadow: '0 8px 24px rgba(36, 72, 120, 0.04)', overflowX: 'auto' }, '& .MuiTablePagination-root': { color: '#536984' } }}
        empty={false} error={false}>
        {children ?? <RecordTable resource={resource} fields={fields} />}
      </List>
    </Stack>
  );
}

export function RecordPage({ resource, id, title, fields, actions, children, afterRecord, queryOptions, fallback }) {
  const params = useParams();
  const result = useGetOne(resource, { id: id ?? params.id }, { retry: false, ...queryOptions });
  const { data, dataUpdatedAt, error, isFetching, isPending, refetch } = result;
  return (
    <Stack spacing={2.5} sx={{ pt: { xs: 1, md: 2 }, pb: 3, minWidth: 0 }}>
      <Title title={title} />
      <Box>
        <Typography component="p" variant="overline" color="primary.main" fontWeight={700} sx={{ letterSpacing: '0.12em', lineHeight: 1.5 }}>WORKSPACE / 管理工作区</Typography>
        <Typography component="h1" variant="h4" fontWeight={700} sx={{ mt: 0.5, letterSpacing: '-0.03em' }}>{title}</Typography>
      </Box>
      <TopToolbar sx={{ justifyContent: 'flex-start', flexWrap: 'wrap', gap: 0.5 }}>
        <BackButton fallback={fallback ?? listPath(resource)} />
        {data && !error && !isFetching && actions?.(data)}
      </TopToolbar>
      {isPending && <LinearProgress aria-label="正在加载详情" />}
      {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} lastUpdated={dataUpdatedAt} />}
      {data && error?.status !== 404 && error?.status !== 403 && (
        <RecordContextProvider value={data}>
          <Card><CardContent><Readout record={data} fields={fields} /></CardContent></Card>
          {children?.(data, result)}
        </RecordContextProvider>
      )}
      {data && error?.status !== 403 && afterRecord?.(data, result)}
    </Stack>
  );
}

export function Panel({ title, children }) {
  return <Card><CardContent><Stack spacing={2}><Typography component="h2" variant="h6" fontWeight={700} sx={{ fontSize: '1.0625rem' }}>{title}</Typography>{children}</Stack></CardContent></Card>;
}
