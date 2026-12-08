import { useEffect, useState } from 'react';
import { Alert, Box, Button, Checkbox, Chip, LinearProgress, Stack, Typography } from '@mui/material';
import { Confirm, SelectInput, TextInput, TopToolbar, required, useDataProvider, useGetOne, useListContext, useNotify } from 'react-admin';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { ActionFeedback, ManagedForm, writeResultUnknown } from './forms.jsx';
import { ingestionPath, rebuildPath } from './jobs.jsx';
import { editPath, listPath, listWithFilter, queryPath, recordPath, withCurrent } from './routes.js';
import { Panel, ReadProblem, Readout, RecordPage, RecordTable, ResourceList, SourceButton, Status, field } from './workspace.jsx';
import { DocumentMetadataInputs, studyChoices, studyStates } from './documentMetadata.jsx';

const metadataFields = [field('display_name', '资料名称'), field('subject', '学科'), field('course', '课程'), field('topic', '主题')];
const formats = { markdown: 'Markdown 文档', html: '网页', pdf: 'PDF 文档', docx: 'Word 文档' };
const qualityLabels = { partial: '部分可用', reliable: '可靠', failed: '解析失败' };
const rebuildLabels = { queued: '重建排队中', running: '索引重建中', failed: '重建失败' };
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
  const { filterValues } = useListContext();
  const filters = JSON.stringify(filterValues ?? {});
  const location = useLocation();
  useEffect(() => { setSelected([]); }, [filters]);
  const choice = {
    ...field('selection', '选择', ({ id, display_name }) => <Checkbox size="small"
      checked={selected.includes(String(id))} onClick={(event) => event.stopPropagation()}
      inputProps={{ 'aria-label': `选择资料 ${display_name}` }}
      onChange={(_, checked) => setSelected((previous) => checked
        ? [...previous, String(id)] : previous.filter((value) => value !== String(id)))} />),
    disableSort: true,
  };
  return <Stack spacing={1}>
    {selected.length > 0 && <Stack direction="row" alignItems="center" flexWrap="wrap" gap={1} sx={{ p: 1.5, borderRadius: 2, bgcolor: '#edf4fc', border: '1px solid', borderColor: 'divider' }}>
      <Typography variant="body2" color="text.secondary">已选择 {selected.length} 份资料</Typography>
      <Button variant="contained" disableElevation component={Link} to={rebuildPath()}
        state={{ ...withCurrent(location.state, location), documentIds: selected }}>
        重建所选资料（{selected.length}）
      </Button>
      <Button onClick={() => setSelected([])}>清除选择</Button>
    </Stack>}
    <RecordTable resource="documents" fields={[choice, ...documentFields]} />
  </Stack>;
}

export function DocumentsList() {
  const filters = ['subject', 'course', 'topic'].map((name, index) => (
    <TextInput key={name} source={name} label={['学科', '课程', '主题'][index]} alwaysOn />
  ));
  filters.push(<SelectInput key="learning_status" source="learning_status" label="学习状态" choices={studyChoices} alwaysOn />);
  return <ResourceList resource="documents" title="知识库" filters={filters}
    sort={{field: 'updated_at', order: 'DESC'}}
    actions={<TopToolbar><SourceButton variant="contained" disableElevation to={ingestionPath}>导入资料</SourceButton></TopToolbar>}>
    <DocumentRows />
  </ResourceList>;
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
    <Panel title="资料章节">
      {chapters.isPending && <LinearProgress aria-label="正在读取章节" />}
      {chapters.error && <ReadProblem error={chapters.error} onRetry={chapters.refetch} />}
      {chapters.data?.items?.length > 0 && <Stack direction="row" flexWrap="wrap" gap={1}>
        {chapters.data.items.map((chapter) => <SourceButton variant="outlined" size="small" key={chapter.id} to={queryPath(recordPath('documents', document.id), {
          blockId: chapter.start_block_id ?? chapter.id, parseVersion: chapters.data.parse_version,
        })}>{chapter.title ?? chapter.heading ?? chapter.id}</SourceButton>)}
      </Stack>}
      {chapters.data?.items?.length === 0 && <Typography color="text.secondary">未识别到独立章节</Typography>}
    </Panel>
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
  const { search } = useLocation();
  return <RecordPage resource="documents" title="资料详情" fields={documentFields}
    actions={(record) => <DocumentActions record={record} />}
    afterRecord={(record, { error, isFetching }) => (
      <DeleteDocument key={record.id} record={record} stale={Boolean(error) || isFetching} missing={error?.status === 404} />
    )}>
    {(record) => <>
      <Panel title="原件与索引"><Readout record={record} fields={[
        field('original_name', '原文件名'), field('file_size', '大小（字节）'), field('active_parse_version', '解析版本'),
        ...metadataFields.slice(1), field('created_at', '创建时间'),
        field('quality', '解析质量', ({ quality }) => quality
          ? <span title={quality}>{qualityLabels[quality] ?? '待核对'}</span> : '—'),
        field('error', '处理错误'),
      ]} /></Panel>
      {record.status === 'ready'
        ? <DocumentContent key={`${record.id}${search}`} document={record} />
        : <Alert severity="info">资料尚未准备完成，可在任务中心跟踪状态。</Alert>}
    </>}
  </RecordPage>;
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
