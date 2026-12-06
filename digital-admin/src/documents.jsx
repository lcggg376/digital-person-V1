import { useEffect, useState } from 'react';
import { Alert, Button, Checkbox, LinearProgress, Stack, Typography } from '@mui/material';
import { Confirm, TextInput, TopToolbar, required, useDataProvider, useGetOne, useListContext, useNotify } from 'react-admin';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { ActionFeedback, ManagedForm, writeResultUnknown } from './forms.jsx';
import { ingestionPath, rebuildPath } from './jobs.jsx';
import { editPath, listPath, listWithFilter, queryPath, recordPath, withCurrent } from './routes.js';
import { Panel, ReadProblem, Readout, RecordPage, RecordTable, ResourceList, SourceButton, field, statusField } from './workspace.jsx';

const documentFields = [field('display_name', '资料名称'), field('format', '格式', undefined, true), field('subject', '学科'),
  field('course', '课程'), field('topic', '主题'), statusField()];
const metadataFields = ['display_name', 'subject', 'course', 'topic'];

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
    {selected.length > 0 && <Stack direction="row" spacing={1}>
      <Button component={Link} to={rebuildPath()}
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
  return <ResourceList resource="documents" title="资料库" filters={filters}
    actions={<TopToolbar><SourceButton to={ingestionPath}>导入资料</SourceButton></TopToolbar>}>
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
      {chapters.data?.items?.map((chapter) => <SourceButton key={chapter.id} to={queryPath(recordPath('documents', document.id), {
        blockId: chapter.start_block_id ?? chapter.id, parseVersion: chapters.data.parse_version,
      })}>{chapter.title ?? chapter.heading ?? chapter.id}</SourceButton>)}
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
      {content.data?.items?.map((item) => <Stack key={item.id} spacing={0.5}>
        <Typography color="text.secondary" variant="caption">原文块 {item.ordinal + 1}</Typography>
        <Typography component="div" sx={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{item.text}</Typography>
      </Stack>)}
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
        field('created_at', '创建时间'), field('quality', '解析质量'), field('error', '处理错误'),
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
      data: Object.fromEntries(metadataFields.map((name) => [name, values[name] ?? null])),
    })} accepted={() => {
      notify('资料信息已保存');
      navigate(recordPath('documents', record.id), { state: location.state });
    }}>
      {documentFields.slice(0, 1).concat(documentFields.slice(2, 5)).map(({ source, label }) => (
        <TextInput key={source} source={source} label={label} fullWidth
          validate={source === 'display_name' ? required('请输入资料名称') : undefined} />
      ))}
    </ManagedForm>
  </Panel>;
}

export function DocumentEdit() {
  return <RecordPage resource="documents" title="编辑资料" fields={documentFields.slice(0, 1)}>
    {(record, { refetch, error, isFetching }) => <DocumentEditForm key={record.id} record={record}
      refetch={refetch} stale={Boolean(error) || isFetching} />}
  </RecordPage>;
}
