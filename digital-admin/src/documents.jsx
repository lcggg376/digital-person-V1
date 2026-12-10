import { useEffect, useRef, useState } from 'react';
import { Accordion, AccordionDetails, AccordionSummary, Alert, Box, Button, Card, Checkbox, Chip, IconButton, LinearProgress, ListItemButton, Popover, Stack, Tab, Tabs, Typography, useMediaQuery } from '@mui/material';
import ExpandMoreOutlined from '@mui/icons-material/ExpandMoreOutlined';
import MoreHorizOutlined from '@mui/icons-material/MoreHorizOutlined';
import MenuBookOutlined from '@mui/icons-material/MenuBookOutlined';
import EditOutlined from '@mui/icons-material/EditOutlined';
import { Confirm, List, SelectInput, TextInput, Title, required, useDataProvider, useGetOne, useListContext, useNotify } from 'react-admin';
import { Link, useLocation, useNavigate, useParams, useSearchParams } from 'react-router-dom';
import { ActionFeedback, ManagedForm, writeResultUnknown } from './forms.jsx';
import { rebuildPath } from './jobs.jsx';
import { editPath, listPath, listWithFilter, queryPath, recordPath, withCurrent } from './routes.js';
import { BackButton, Panel, ReadProblem, Readout, RecordPage, RecordTable, SourceButton, Status, field } from './workspace.jsx';
import { DocumentMetadataInputs, studyChoices, studyStates } from './documentMetadata.jsx';

const metadataFields = [field('display_name', '资料名称'), field('subject', '学科'), field('course', '课程'), field('topic', '主题')];
const formats = { markdown: 'Markdown 文档', html: '网页', pdf: 'PDF 文档', docx: 'Word 文档' };
const qualityLabels = { partial: '部分可用', reliable: '可靠', failed: '解析失败' };
const rebuildLabels = { queued: '重建排队中', running: '索引重建中', failed: '重建失败' };
const documentTime = (value) => value ? new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', dateStyle: 'short', timeStyle: 'short' }).format(new Date(value)) : '—';
const documentFields = [field('display_name', '资料名称', ({ display_name }) =>
    <Typography component="span" fontWeight={700} sx={{ color: 'text.primary', overflowWrap: 'anywhere' }}>{display_name || '—'}</Typography>),
  field('format', '格式', ({ format }) => <Typography component="span" variant="body2" color="text.secondary" title={format}>{formats[format] ?? '未知格式'}</Typography>, true),
  field('tags', '标签', ({ tags }) => Array.isArray(tags) && tags.length
    ? <Stack direction="row" flexWrap="wrap" gap={0.5}>{tags.map((tag, index) => <Chip key={`${tag}-${index}`} size="small" label={tag} variant="outlined" />)}</Stack> : '—', true),
  field('learning_status', '学习状态', ({ learning_status: value }) => <Chip size="small" variant="outlined" title={value} label={studyStates[value] ?? '未标记'} />),
  field('status', '索引状态', ({ status, reindex_status: rebuild }) => rebuildLabels[rebuild]
    ? <Chip label={rebuildLabels[rebuild]} title={`索引 ${status} / 重建 ${rebuild}`} size="small"
      color={rebuild === 'failed' ? 'error' : 'info'} />
    : <span title={status}><Status value={status} /></span>),
  field('chunk_count', '片段数'),
  field('updated_at', '更新时间', ({ updated_at: value }) => value ? new Date(value).toLocaleString('zh-CN') : '—'),
];

function DocumentRows() {
  const [selected, setSelected] = useState([]);
  const [activeId, setActiveId] = useState(null);
  const [width, setWidth] = useState(() => {
    try { const value = Number(localStorage.getItem('admin.document-list-width')); return value >= 260 && value <= 520 ? value : 320; } catch { return 320; }
  });
  const container = useRef(null);
  const desktop = useMediaQuery('(min-width:1100px)');
  const { data, error, isPending, filterValues, refetch, total, page, perPage, setPage } = useListContext();
  const filters = JSON.stringify(filterValues ?? {});
  const location = useLocation();
  useEffect(() => { setSelected([]); }, [filters]);
  useEffect(() => { if (total > 0 && page > Math.ceil(total / perPage)) setPage(Math.ceil(total / perPage)); }, [total, page, perPage, setPage]);
  const current = data?.find((record) => String(record.id) === activeId) ?? data?.[0];
  const resize = (value) => {
    const maximum = Math.min(520, (container.current?.clientWidth ?? 1000) - 520);
    const next = Math.max(260, Math.min(maximum, value));
    setWidth(next);
    try { localStorage.setItem('admin.document-list-width', String(next)); } catch { /* Session remains adjustable when storage is unavailable. */ }
  };
  useEffect(() => {
    if (!desktop || !container.current) return;
    const observer = new ResizeObserver(() => {
      const maximum = Math.max(260, Math.min(520, container.current.clientWidth - 520));
      if (width > maximum) resize(maximum);
    });
    observer.observe(container.current);
    return () => observer.disconnect();
  }, [desktop, width, data?.length]);
  return <Stack spacing={1}>
    {selected.length > 0 && <Stack direction="row" alignItems="center" flexWrap="wrap" gap={1} sx={{ p: 1.5, borderRadius: 2, bgcolor: '#edf4fc', border: '1px solid', borderColor: 'divider' }}>
      <Typography variant="body2" color="text.secondary">已选择 {selected.length} 份资料</Typography>
      <Button variant="contained" disableElevation component={Link} to={rebuildPath()}
        state={{ ...withCurrent(location.state, location), documentIds: selected }}>
        重建所选资料（{selected.length}）
      </Button>
      <Button onClick={() => setSelected([])}>清除选择</Button>
    </Stack>}
    {isPending && <LinearProgress aria-label="正在读取资料" />}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} />}
    {!isPending && !error && !data?.length && <Alert severity="info">{Object.values(filterValues).some(Boolean) ? '无匹配资料，请调整筛选条件。' : '尚未导入资料。'}</Alert>}
    {Boolean(data?.length) && <Box ref={container} sx={{ display: 'grid', gridTemplateColumns: desktop ? `${width}px 16px minmax(0, 1fr)` : 'minmax(0, 1fr)', alignItems: 'start', minWidth: 0 }}>
      <Card sx={{ overflow: 'hidden', minWidth: 0 }}>
        <Typography fontWeight={700} px={2} py={1.5} sx={{ borderBottom: '1px solid', borderColor: 'divider' }}>资料列表 <Typography component="span" variant="caption" color="text.secondary">{total} 份</Typography></Typography>
        <Box sx={{ maxHeight: desktop ? 'calc(100vh - 245px)' : 310, overflowY: 'auto' }}>
          {data.map((record) => <Box key={record.id} sx={{ display: 'flex', borderBottom: '1px solid', borderColor: 'divider', bgcolor: current?.id === record.id ? '#dfeafc' : undefined }}>
            <Checkbox size="small" sx={{ alignSelf: 'center', px: 0.75 }} checked={selected.includes(String(record.id))}
              inputProps={{ 'aria-label': `选择资料 ${record.display_name}` }} onChange={(_, checked) => setSelected((previous) => checked ? [...previous, String(record.id)] : previous.filter((value) => value !== String(record.id)))} />
            <ListItemButton aria-label={`查看资料 ${record.display_name}`} aria-current={current?.id === record.id ? 'true' : undefined} onClick={() => setActiveId(String(record.id))} sx={{ minWidth: 0, minHeight: 72, pl: 0.5, pr: 1.5, py: 1 }}>
              <Box sx={{ minWidth: 0, width: '100%' }}>
                <Typography noWrap title={record.display_name} fontSize={13} fontWeight={700}>{record.display_name}</Typography>
                <Stack direction="row" alignItems="center" spacing={0.75} mt={0.5}>
                  <Typography variant="caption" color="primary">{record.format === 'markdown' ? 'MD' : record.format?.toUpperCase()}</Typography>
                  <Status value={record.status} />
                  <Typography variant="caption" color="text.secondary">{record.chunk_count ?? 0} 个片段</Typography>
                </Stack>
              </Box>
            </ListItemButton>
          </Box>)}
        </Box>
      </Card>
      {desktop && <Box role="separator" tabIndex={0} aria-label="调整资料列表宽度" aria-orientation="vertical" aria-valuemin={260} aria-valuemax={520} aria-valuenow={Math.round(width)}
        onDoubleClick={() => resize(320)} onKeyDown={(event) => { if (['ArrowLeft', 'ArrowRight', 'Home'].includes(event.key)) { event.preventDefault(); resize(event.key === 'Home' ? 320 : width + (event.key === 'ArrowLeft' ? -20 : 20)); } }}
        onPointerDown={(event) => { event.preventDefault(); event.currentTarget.setPointerCapture(event.pointerId); }}
        onPointerMove={(event) => { if (event.currentTarget.hasPointerCapture(event.pointerId)) resize(event.clientX - container.current.getBoundingClientRect().left); }}
        onPointerUp={(event) => { if (event.currentTarget.hasPointerCapture(event.pointerId)) event.currentTarget.releasePointerCapture(event.pointerId); }}
        title="拖动调宽；方向键微调；双击或 Home 恢复" sx={{ alignSelf: 'stretch', minHeight: 340, cursor: 'col-resize', touchAction: 'none', display: 'grid', placeItems: 'center', outlineOffset: -2, '&:hover, &:focus-visible': { bgcolor: '#dfeafc' }, '&::after': { content: '"‹›"', bgcolor: 'background.paper', color: 'primary.main', border: '1px solid', borderColor: 'divider', borderRadius: 1, py: 1, fontSize: 11 } }} />}
      {current && <DocumentDetails key={current.id} id={current.id} embedded />}
    </Box>}
  </Stack>;
}

export function DocumentsList() {
  const filters = ['subject', 'course', 'topic'].map((name, index) => (
    <TextInput key={name} source={name} label={['学科', '课程', '主题'][index]} variant="outlined" />
  ));
  filters.unshift(<TextInput key="q" source="q" label="搜索资料名称" variant="outlined" alwaysOn />);
  filters.push(<SelectInput key="status" source="status" label="处理状态" variant="outlined" choices={[{ id: 'ready', name: '就绪' }, { id: 'queued', name: '排队中' }, { id: 'running', name: '处理中' }, { id: 'failed', name: '失败' }]} alwaysOn />);
  filters.push(<SelectInput key="learning_status" source="learning_status" label="学习状态" choices={studyChoices} variant="outlined" />);
  return <List resource="documents" title="资料管理" filters={filters} exporter={false} empty={false} error={false}
    sort={{field: 'updated_at', order: 'DESC'}}
    queryOptions={{ retry: false }}
    sx={{ '& .RaList-content': { bgcolor: 'transparent', boxShadow: 'none', border: 0 },
      '& .RaList-actions': { flexDirection: 'row', flexWrap: 'wrap', alignItems: 'center', justifyContent: 'flex-start', gap: 1, minHeight: 40, mb: 1.5, bgcolor: 'transparent' },
      '& .RaList-actions > span': { display: 'none' },
      '& .RaList-actions > form': { flex: '0 1 auto', minWidth: 0, width: 'auto', minHeight: 0, p: 0, gap: 1 },
      '& .RaList-actions > .MuiToolbar-root': { flex: '0 0 auto', minHeight: 36, p: 0, bgcolor: 'transparent' },
      '& .filter-field': { width: 'auto', maxWidth: '100%' },
      '& .filter-field .MuiFormControl-root': { m: 0, minWidth: 140 },
      '& .filter-field[data-source="q"] .MuiFormControl-root': { width: { xs: 210, sm: 280 } },
      '& .RaFilterFormInput-spacer': { display: 'none' },
    }}>
    <DocumentRows />
  </List>;
}

function DeleteDocument({ record, stale, missing }) {
  const [confirm, setConfirm] = useState(false);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(null);
  const [readError, setReadError] = useState(null);
  const provider = useDataProvider();
  const navigate = useNavigate();
  const notify = useNotify();
  const location = useLocation();
  const unknown = writeResultUnknown(error);
  const finish = () => {
    notify('资料已删除，可查看清理状态');
    navigate(recordPath('deletion-cleanups', record.id), { replace: true, state: { trail: location.state?.trail ?? [] } });
  };

  const remove = async () => {
    if (pending || stale || unknown) return;
    setPending(true);
    setError(null);
    setReadError(null);
    try {
      await provider.delete('documents', { id: record.id, previousData: record });
      finish();
    } catch (failure) {
      setError(failure);
      setConfirm(false);
    } finally { setPending(false); }
  };

  const verify = async () => {
    setPending(true);
    setReadError(null);
    try {
      await provider.getOne('deletion-cleanups', { id: record.id });
      finish();
    } catch (failure) {
      if (failure.status === 409 && failure.code === 'NOT_DELETED') {
        setError(null);
      } else {
        setReadError(failure);
      }
    } finally { setPending(false); }
  };

  if (missing && !unknown && !pending) return null;

  return <Panel title="删除管理">
    <Button color="error" onClick={() => setConfirm(true)} disabled={pending || stale || unknown}>删除此资料</Button>
    <Confirm isOpen={confirm} loading={pending || stale} title={`删除「${record.display_name}」？`}
      content="将使原件、索引和相关引用失效。已确认整理及学习记录保留，所用来源会标为失效。"
      confirm="确认删除" cancel="取消" confirmColor="warning" onConfirm={remove} onClose={() => !pending && setConfirm(false)} />
    <ActionFeedback error={error} unknown={unknown} retryRead={unknown && !pending ? verify : undefined} />
    {readError && <Alert severity="error">核对清理状态失败。{readError.message}</Alert>}
  </Panel>;
}

function DocumentContent({ document }) {
  const [search] = useSearchParams();
  const [offset, setOffset] = useState(null);
  const parseVersion = search.get('parseVersion') ?? document.active_parse_version ?? document.parse_version;
  const requestedBlock = search.get('blockId');
  const limit = 20;
  const content = useGetOne('document-content', { id: document.id, meta: {
    limit, offset: offset ?? undefined, blockId: offset === null ? requestedBlock : undefined, parseVersion,
  } }, { retry: false });
  const chapters = useGetOne('document-chapters', { id: document.id }, { retry: false });
  const start = content.data?.offset ?? 0;

  return <>
    <Accordion disableGutters elevation={0} sx={{ border: '1px solid', borderColor: 'divider', borderRadius: '8px !important', '&:before': { display: 'none' } }}>
      <AccordionSummary expandIcon={<ExpandMoreOutlined />}><Typography fontWeight={700}>目录与章节{chapters.data?.items?.length ? ` · ${chapters.data.items.length} 节` : ''}</Typography></AccordionSummary>
      <AccordionDetails sx={{ maxHeight: 200, overflowY: 'auto' }}>
      {chapters.isPending && <LinearProgress aria-label="正在读取章节" />}
      {chapters.error && <ReadProblem error={chapters.error} onRetry={chapters.refetch} />}
      {chapters.data?.items?.length > 0 && <Stack direction="row" flexWrap="wrap" gap={1}>
        {chapters.data.items.map((chapter) => <SourceButton variant="outlined" size="small" key={chapter.id} to={queryPath(recordPath('documents', document.id), {
          blockId: chapter.start_block_id ?? chapter.id, parseVersion: chapters.data.parse_version,
        })}>{chapter.title ?? chapter.heading ?? chapter.id}</SourceButton>)}
      </Stack>}
      {chapters.data?.items?.length === 0 && <Typography color="text.secondary">未识别到独立章节</Typography>}
      </AccordionDetails>
    </Accordion>
    <Panel title="解析正文">
      {content.isPending && <LinearProgress aria-label="正在读取正文" />}
      {content.error && (
        ['SOURCE_VERSION_CHANGED', 'SOURCE_NOT_FOUND', 'DOCUMENT_DELETED'].includes(content.error.code)
          ? <Alert severity="warning">来源已失效</Alert>
          : <ReadProblem error={content.error} onRetry={content.refetch} />
      )}
      {content.data?.warnings?.length > 0 && <Alert severity="info">{content.data.warnings.map((warning) => typeof warning === 'string' ? warning : warning.message ?? warning.code).filter(Boolean).join('、')}</Alert>}
      {content.data?.items?.map((item) => <Box key={item.id} sx={{ py: 1.5, borderBottom: '1px solid', borderColor: 'divider' }}>
        <Typography color="text.secondary" variant="caption" fontWeight={700}>原文块 {item.ordinal + 1}</Typography>
        <Typography component="div" sx={{ mt: 0.75, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', lineHeight: 1.8 }}>{item.text}</Typography>
      </Box>)}
      {content.data?.items?.length > 0 && <Stack direction="row" spacing={1}>
        <Button disabled={start === 0} onClick={() => setOffset(Math.max(0, start - limit))}>上一段</Button>
        <Button disabled={start + limit >= content.data.total} onClick={() => setOffset(start + limit)}>下一段</Button>
      </Stack>}
    </Panel>
  </>;
}

function DocumentActions({ record }) {
  const location = useLocation();
  return <>
    <SourceButton to={editPath('documents', record.id)}>编辑资料</SourceButton>
    {record.status === 'ready' && <Button component={Link} to={rebuildPath()}
      state={{ ...withCurrent(location.state, location), documentIds: [String(record.id)] }}>重建此资料</Button>}
    {record.job_id && <SourceButton to={recordPath('jobs', record.job_id)}>查看入库任务</SourceButton>}
    <SourceButton to={listWithFilter('learning-topics', { document_id: record.id })}>资料主题</SourceButton>
    <SourceButton to={listWithFilter('organization-jobs', { document_id: record.id })}>整理任务</SourceButton>
    <SourceButton to={listWithFilter('organization-suggestions', { document_id: record.id })}>整理建议</SourceButton>
    {record.status === 'ready' && <SourceButton to={queryPath('/admin/organization-jobs/create', { document_id: record.id })}>发起整理</SourceButton>}
  </>;
}

export function DocumentShow() {
  const { id } = useParams();
  return <Stack spacing={1.5}><Title title="资料详情" /><Box><BackButton fallback={listPath('documents')} label="返回资料列表" /></Box><DocumentDetails key={id} id={id} /></Stack>;
}

function DocumentDetails({ id, embedded = false }) {
  const { search } = useLocation();
  const [tab, setTab] = useState(() => new URLSearchParams(search).has('blockId') ? 1 : 0);
  const [anchor, setAnchor] = useState(null);
  const [manage, setManage] = useState(false);
  const query = useGetOne('documents', { id }, { retry: false });
  const { data: record, error, isPending, isFetching, refetch, dataUpdatedAt } = query;
  useEffect(() => { if (new URLSearchParams(search).has('blockId')) setTab(1); }, [search]);
  const available = record && error?.status !== 404 && error?.status !== 403;
  const stale = Boolean(error) || isFetching;
  return <Stack spacing={1.5} sx={{ minWidth: 0, mt: { xs: embedded ? 2 : 0, lg: 0 } }}>
    {isPending && <LinearProgress aria-label="正在读取资料详情" />}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(record)} lastUpdated={dataUpdatedAt} />}
    {available && <Card sx={{ minWidth: 0, containerType: 'inline-size' }}>
      <Stack direction={{ xs: 'column', md: 'row' }} justifyContent="space-between" alignItems={{ md: 'center' }} gap={1.5} p={2.5}>
        <Box sx={{ minWidth: 0 }}><Typography component="h1" fontSize={20} fontWeight={700} sx={{ overflowWrap: 'anywhere' }}>{record.display_name}</Typography>
          <Stack direction="row" spacing={1} alignItems="center" mt={1}><Status value={record.status} /><Typography variant="caption" color="text.secondary">{record.tags?.join(' · ') || '无标签'}</Typography></Stack>
        </Box>
        <Stack direction="row" gap={1} flexShrink={0}>
          <Button component="a" href={`/api/v1/knowledge/documents/${encodeURIComponent(record.id)}/reader`} target="_blank" rel="noopener" variant="contained" startIcon={<MenuBookOutlined />} disabled={stale}>查看原文</Button>
          {!stale && <SourceButton variant="outlined" startIcon={<EditOutlined />} to={editPath('documents', record.id)}>编辑信息</SourceButton>}
          <IconButton aria-label="更多资料操作" onClick={(event) => setAnchor(event.currentTarget)} disabled={stale}><MoreHorizOutlined /></IconButton>
        </Stack>
      </Stack>
      <Popover open={Boolean(anchor)} anchorEl={anchor} onClose={() => setAnchor(null)} anchorOrigin={{ vertical: 'bottom', horizontal: 'right' }} transformOrigin={{ vertical: 'top', horizontal: 'right' }}>
        <Stack sx={{ p: 1, minWidth: 180, '& .MuiButton-root': { justifyContent: 'flex-start' } }} onClick={() => setAnchor(null)}>
          {!stale && <DocumentActions record={record} />}
          <Button color="error" onClick={() => setManage(true)}>删除管理</Button>
        </Stack>
      </Popover>
      <Tabs value={tab} onChange={(_, next) => setTab(next)} variant="scrollable" scrollButtons="auto" aria-label="资料详情分类" sx={{ minHeight: 42, px: 2, bgcolor: '#f5f8fd', borderBlock: '1px solid', borderColor: 'divider', '& .MuiTab-root': { minHeight: 42, minWidth: 0, mr: 2.5, px: 0, fontSize: 13 } }}>
        <Tab label="资料信息" /><Tab label="解析情况" /><Tab label="学习记录" />
      </Tabs>
      <Box sx={{ p: 2.5, '& dl dt, & dl dd': { pt: 1, pb: 1 } }}>
        {tab === 0 && <Box sx={{ display: 'grid', gridTemplateColumns: 'minmax(0, 1fr)', '@container (min-width: 740px)': { gridTemplateColumns: 'minmax(0, 1.2fr) minmax(0, 1fr)' }, gap: 3 }}>
          <Box><Typography component="h2" fontSize={14} fontWeight={700} mb={1}>文件与分类</Typography><Readout record={record} fields={[
            field('original_name', '文件名'), documentFields[1], ...metadataFields.slice(1), documentFields[2], field('file_size', '大小（字节）'), documentFields.at(-1),
          ]} /></Box>
          <Box><Typography component="h2" fontSize={14} fontWeight={700} mb={1}>处理与学习</Typography><Readout record={record} fields={[
            documentFields[4], documentFields[5], documentFields[3],
            field('quality', '解析质量', ({ quality }) => quality ? <span title={quality}>{qualityLabels[quality] ?? '待核对'}</span> : '—'),
            field('active_parse_version', '解析版本'), field('created_at', '创建时间', ({ created_at }) => documentTime(created_at)), field('error', '处理错误'),
          ]} /></Box>
        </Box>}
        {tab === 1 && (record.status === 'ready' ? <Stack spacing={1.5}><DocumentContent key={`${record.id}${search}`} document={record} /></Stack> : <Alert severity="info">资料尚未准备完成，可在任务中心跟踪状态。</Alert>)}
        {tab === 2 && <List resource="learning-records" filter={{ document_id: record.id }} sort={{ field: 'updated_at', order: 'DESC' }} disableSyncWithLocation storeKey={`document-learning-${record.id}`} title={false} actions={false} exporter={false} empty={false} error={false} queryOptions={{ retry: false }}>
          <RecordTable resource="learning-records" fields={[field('document_name', '资料'), field('phase', '学习环节', undefined, true), field('updated_at', '最近学习时间'), field('status', '状态', ({ status }) => <Status value={status} />)]} />
        </List>}
      </Box>
    </Card>}
    {record && error?.status !== 403 && <Box sx={{ display: manage ? 'block' : 'none' }}>
      <DeleteDocument record={record} stale={stale} missing={error?.status === 404} />
    </Box>}
  </Stack>;
}

function DocumentEditForm({ record, refetch, stale }) {
  const provider = useDataProvider();
  const location = useLocation();
  const navigate = useNavigate();
  const notify = useNotify();
  const [defaults] = useState(record);
  return <Panel title="修改资料信息">
    <ManagedForm defaults={defaults} disabled={stale} reconcile={async () => {
      const result = await refetch();
      if (result.error) throw result.error;
    }} send={(values) => provider.update('documents', {
      id: record.id,
      data: {
        ...Object.fromEntries(metadataFields.map(({ source }) => [source, values[source] ?? null])),
        tags: values.tags ?? [],
        learning_status: values.learning_status ?? 'not_started',
      },
    })} accepted={() => {
      notify('资料信息已保存');
      navigate(recordPath('documents', record.id), { state: location.state });
    }}>
      {metadataFields.map(({ source, label }) => (
        <TextInput key={source} source={source} label={label} fullWidth
          validate={source === 'display_name' ? required('请输入资料名称') : undefined} />
      ))}
      <DocumentMetadataInputs />
    </ManagedForm>
  </Panel>;
}

export function DocumentEdit() {
  return <RecordPage resource="documents" title="编辑资料" fields={documentFields.slice(0, 1)}>
    {(record, { refetch, error, isFetching }) => <DocumentEditForm key={record.id} record={record}
      refetch={refetch} stale={Boolean(error) || isFetching} />}
  </RecordPage>;
}
