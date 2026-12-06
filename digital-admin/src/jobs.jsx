import { useEffect, useRef, useState } from 'react';
import { Alert, Button, Checkbox, LinearProgress, Pagination, Stack, Typography } from '@mui/material';
import {
  CheckboxGroupInput, FileField, FileInput, SelectInput, Title, TopToolbar,
  required, useDataProvider, useGetList, useGetMany, useNotify,
} from 'react-admin';
import { Link as RouteLink, useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { ActionFeedback, ManagedForm } from './forms.jsx';
import { listPath, queryPath, recordPath, withCurrent } from './routes.js';
import {
  BackButton, Panel, ReadProblem, Readout, RecordPage, ResourceList,
  SourceButton, Status, field, statusField,
} from './workspace.jsx';
import { DocumentMetadataInputs } from './documentMetadata.jsx';

const submitLabels = { knowledge_ingestion: '知识摄取', knowledge_rebuild: '知识重建', overall_evaluation: '整体评测' };
const jobLabels = { ...submitLabels, knowledge_organization: '知识整理', memory_extraction: '记忆提炼', deletion_cleanup: '删除清理' };
const stageLabels = {
  queued: '排队中', starting: '正在准备', parsing: '解析文件', embedding: '生成检索向量',
  publishing: '发布索引', ready: '索引可用', rebuilding: '重建索引', evaluation: '运行评测',
  interrupted: '已中断', cleanup: '清理原件和索引', working: '提炼中', done: '已完成', stopped: '已停止',
};
const jobStatuses = {
  queued: '排队中', running: '运行中', succeeded: '成功', partially_succeeded: '部分成功', failed: '失败', cancelled: '已取消',
};
const choices = (labels) => Object.entries(labels).map(([id, name]) => ({ id, name }));
export const moduleLabels = { knowledge_pipeline: '知识管线', agent: '智能体', learning: '学习', voice: '语音', personality: '人格' };
const active = (job) => job && ['queued', 'running'].includes(job.status);
const evaluationPath = () => queryPath('/admin/jobs/create', { type: 'overall_evaluation' });
export const evaluationAction = <SourceButton to={evaluationPath()}>发起整体评测</SourceButton>;
export const rebuildPath = () => queryPath('/admin/jobs/create', { type: 'knowledge_rebuild' });
export const ingestionPath = queryPath('/admin/jobs/create', { type: 'knowledge_ingestion' });

const jobFields = [
  field('id', '任务号'), field('type', '类型', ({ type }) => <span title={type}>{jobLabels[type] ?? '其他任务'}</span>), statusField(),
  field('stage', '阶段', ({ stage }) => stage
    ? <span title={stage}>{stageLabels[stage] ?? jobStatuses[stage] ?? moduleLabels[stage] ?? '执行中'}</span> : '—', true),
  ...[['created_at', '创建时间'], ['updated_at', '最后更新时间']].map(([key, label]) => (
    field(key, label, (record) => record[key] ? new Date(record[key]).toLocaleString('zh-CN') : '—')
  )),
];

export function JobsList() {
  return <ResourceList resource="jobs" title="任务中心" fields={jobFields}
    filters={[
      <SelectInput key="type" source="type" label="任务类型" choices={choices(jobLabels)} alwaysOn />,
      <SelectInput key="status" source="status" label="状态" choices={choices(jobStatuses)} alwaysOn />,
    ]}
    sort={{ field: 'created_at', order: 'DESC' }}
    queryOptions={{ refetchInterval: (query) => query.state.data?.data?.some(active) ? 2000 : false }}
    actions={<TopToolbar><SourceButton to={ingestionPath}>导入资料</SourceButton>{evaluationAction}</TopToolbar>} />;
}

const accept = {
  'application/pdf': ['.pdf'],
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document': ['.docx'],
  'text/markdown': ['.md', '.markdown'],
  'text/html': ['.html', '.htm'],
};

function SelectedDocuments({ ids, remove }) {
  const { data, error, isPending, refetch } = useGetMany('documents', { ids }, { enabled: ids.length > 0, retry: false });
  if (isPending) return <LinearProgress aria-label="正在读取所选资料" />;
  if (error) return <ReadProblem error={error} onRetry={refetch} />;
  const names = new Map(data?.map((item) => [String(item.id), item.display_name]));
  return <Panel title={`待重建资料（${ids.length}）`}>
    {ids.map((id) => <Stack key={id} direction="row" spacing={1} alignItems="center">
      <Typography>{names.get(id) ?? '资料不可用'} <Typography component="span" color="text.secondary">{id}</Typography></Typography>
      <Button size="small" onClick={() => remove(id)}>移出本次重建</Button>
    </Stack>)}
  </Panel>;
}

export function JobCreate() {
  const location = useLocation();
  const [search] = useSearchParams();
  const type = search.get('type') ?? 'knowledge_ingestion';
  const [ids, setIds] = useState(() => Array.isArray(location.state?.documentIds)
    ? [...new Set(location.state.documentIds.map(String))] : []);
  const provider = useDataProvider();
  const navigate = useNavigate();
  const notify = useNotify();
  const isRebuild = type === 'knowledge_rebuild';
  const isEvaluation = type === 'overall_evaluation';
  const defaults = isEvaluation ? { modules: Object.keys(moduleLabels), model_mode: 'controlled' } : {};
  if (!(type in submitLabels)) return <Alert severity="error">未识别的任务类型。<SourceButton to={listPath('jobs')}>返回任务中心</SourceButton></Alert>;

  return <Stack spacing={2}>
    <Title title={jobLabels[type]} />
    <TopToolbar><BackButton fallback={listPath(isRebuild ? 'documents' : 'jobs')} /></TopToolbar>
    {isRebuild && ids.length === 0 ? (
      <Alert severity="info">请先返回资料列表勾选待重建资料。<SourceButton to={listPath('documents')}>前往资料列表</SourceButton></Alert>
    ) : (
      <Panel title={jobLabels[type]}>
        {isRebuild && <SelectedDocuments ids={ids} remove={(id) => setIds((previous) => previous.filter((item) => item !== id))} />}
        <ManagedForm key={isRebuild ? `${type}:${ids.join(',')}` : type} defaults={defaults} replayable allowPristine={isRebuild || isEvaluation}
          label={isEvaluation ? '发起整体评测' : isRebuild ? '提交重建' : '提交导入'}
          send={async (values, key) => {
            const data = isRebuild ? { type, document_ids: ids } : { type, ...values };
            return (await provider.create('jobs', { data, meta: { idempotencyKey: key } })).data;
          }}
          accepted={(record) => {
            notify('任务已受理');
            navigate(recordPath('jobs', record.id), { replace: true, state: { trail: location.state?.trail ?? [] } });
          }}>
          {type === 'knowledge_ingestion' && <>
            <FileInput source="file" label="本地资料" accept={accept} helperText="支持 PDF、DOCX、Markdown 和 HTML，单份最多 5 MiB"
              maxSize={5 * 1024 * 1024} validate={required('请选择资料文件')}>
              <FileField source="src" title="title" />
            </FileInput>
            <DocumentMetadataInputs />
          </>}
          {isEvaluation && <>
            <CheckboxGroupInput source="modules" label="评测模块" choices={choices(moduleLabels)}
              validate={(values) => values?.length ? undefined : '至少选择一个模块'} />
            <SelectInput source="model_mode" label="执行模式" choices={choices({ controlled: '受控模式', real: '真实模式' })}
              validate={required('请选择执行模式')} />
          </>}
        </ManagedForm>
      </Panel>
    )}
  </Stack>;
}

function JobItems({ job }) {
  const [page, setPage] = useState(1);
  const [selected, setSelected] = useState([]);
  const perPage = 20;
  const rebuild = job.type === 'knowledge_rebuild';
  const running = active(job);
  const needsFinalRead = useRef(running);
  const location = useLocation();
  const result = useGetList('job-items', {
    pagination: { page, perPage }, filter: { job_id: job.id },
  }, { retry: false, refetchInterval: running ? 2000 : false });
  const { data, total, dataUpdatedAt, error, isFetching, isPending, refetch } = result;
  useEffect(() => {
    if (!running && needsFinalRead.current && !isFetching) {
      needsFinalRead.current = false;
      refetch();
    }
  }, [running, isFetching, refetch]);
  const canRetryItems = rebuild && !running && !needsFinalRead.current && !isFetching && !error;
  return <Panel title={rebuild ? '资料分项' : '模块进度'}>
    {isPending && <LinearProgress aria-label="正在读取分项" />}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} lastUpdated={dataUpdatedAt} />}
    {!error && total === 0 && <Typography>分项尚未产生</Typography>}
    {data?.map((item) => {
      const docId = item.document_id ?? item.target?.document_id;
      const moduleId = item.module ?? item.module_id;
      const reason = item.error?.message ?? item.reason ?? item.error_message;
      return <Stack direction={{ xs: 'column', sm: 'row' }} spacing={1} key={item.id ?? docId ?? moduleId} alignItems="center">
        {canRetryItems && item.status === 'failed' && item.retryable === true && docId && (
          <Checkbox checked={selected.includes(String(docId))} inputProps={{ 'aria-label': `重试资料 ${docId}` }}
            onChange={(_, checked) => setSelected((previous) => checked
              ? [...previous, String(docId)] : previous.filter((id) => id !== String(docId)))} />
        )}
        <Typography>{item.document_name ?? (moduleLabels[moduleId] ?? moduleId) ?? docId ?? item.id}</Typography>
        <Status value={item.status} />
        {reason && <Typography color="text.secondary">{reason}</Typography>}
        {docId && ['succeeded', 'ready'].includes(item.status) && <SourceButton size="small" to={recordPath('documents', docId)}>查看资料</SourceButton>}
      </Stack>;
    })}
    {total > perPage && <Pagination count={Math.ceil(total / perPage)} page={page} onChange={(_, next) => setPage(next)}
      getItemAriaLabel={(type, number) => ({ first: '第一页', last: '最后一页', previous: '上一页', next: '下一页' }[type] ?? `第 ${number} 页`)} />}
    {canRetryItems && selected.length > 0 && <Button component={RouteLink} to={rebuildPath()}
      state={{ ...withCurrent(location.state, location), documentIds: selected }}>
      重建所选失败资料（{selected.length}）
    </Button>}
  </Panel>;
}

function IngestionRetry({ job, canWrite }) {
  const provider = useDataProvider();
  const location = useLocation();
  const navigate = useNavigate();
  const notify = useNotify();
  const [requestUnconfirmed, setRequestUnconfirmed] = useState(false);
  if (!job.can_retry && !requestUnconfirmed) return null;
  return <Panel title="索引重试">
    <Typography>重新使用已保存的原件执行入库，保留本次失败记录。</Typography>
    <ManagedForm label="提交索引重试" allowPristine replayable disabled={!canWrite && !requestUnconfirmed}
      send={async (_, key) => {
        setRequestUnconfirmed(true);
        try {
          return await provider.retryIngestion(job.id, key);
        } catch (error) {
          if (error.status >= 400 && error.status < 500) setRequestUnconfirmed(false);
          throw error;
        }
      }}
      accepted={(record) => {
        if (!record?.id) return;
        setRequestUnconfirmed(false);
        notify('重试任务已受理');
        navigate(recordPath('jobs', record.id), { state: { ...withCurrent(location.state, location), originalJobId: job.id } });
      }} />
  </Panel>;
}

function OtherRetry({ job, canWrite, refetch }) {
  const provider = useDataProvider();
  const location = useLocation();
  const navigate = useNavigate();
  const notify = useNotify();
  const target = job.target ?? {};
  const supported = ['overall_evaluation', 'knowledge_organization', 'memory_extraction', 'deletion_cleanup'];
  if (!job.can_retry || job.status !== 'failed' || !supported.includes(job.type)) return null;
  return <Panel title="重新发起任务">
    <ManagedForm label="重新发起" replayable={job.type !== 'deletion_cleanup'} allowPristine disabled={!canWrite}
      send={async (_, key) => {
        switch (job.type) {
          case 'overall_evaluation':
            return (await provider.create('jobs', {
              data: { type: job.type, modules: target.modules, model_mode: target.model_mode },
              meta: { idempotencyKey: key },
            })).data;
          case 'knowledge_organization':
            return (await provider.create('organization-jobs', {
              data: { document_id: target.document_id, chapter_id: target.chapter_id },
              meta: { idempotencyKey: key },
            })).data;
          case 'memory_extraction':
            return provider.request(`/jobs/${encodeURIComponent(job.id)}/retry-memory`, { method: 'POST', key });
          default:
            return provider.retryCleanup(target.document_id);
        }
      }}
      accepted={(record) => {
        notify('任务已受理');
        if (!record?.id || record.id === job.id) refetch();
        else navigate(recordPath('jobs', record.id), {
          state: { ...withCurrent(location.state, location), originalJobId: job.id },
        });
      }} />
  </Panel>;
}

function JobResult({ job, canWrite, refetch }) {
  const location = useLocation();
  const result = job.result ?? {};
  const counters = job.progress ?? {};
  const reportId = result.report_id ?? job.report_id;
  const docId = result.document_id;
  const originalId = job.retry_of ?? location.state?.originalJobId;
  const error = job.error;
  const total = counters.total;
  const finished = counters.completed ?? (Number.isInteger(counters.succeeded) && Number.isInteger(counters.failed)
    ? counters.succeeded + counters.failed : null);
  const determinate = Number.isInteger(finished) && Number.isInteger(total) && total > 0;
  return <>
    {error && <ActionFeedback error={{ message: error.message ?? error.reason ?? '任务未完成' }} />}
    <Panel title="执行结果">
      {(active(job) || determinate) && <LinearProgress aria-label="任务进度"
        variant={determinate ? 'determinate' : 'indeterminate'}
        value={determinate ? Math.min(100, 100 * finished / total) : undefined} />}
      {determinate && <Typography>已完成 {finished} / {total}，成功 {counters.succeeded}，失败 {counters.failed}</Typography>}
      {Number.isInteger(counters.block_count) && <Typography>正文块 {counters.block_count}</Typography>}
      {Number.isInteger(counters.chunk_count) && <Typography>索引片段 {counters.chunk_count}</Typography>}
      <Readout record={job} fields={[
        field('progress', '进度明细'), field('target', '任务目标'), field('result', '结果明细'),
      ]} />
      {active(job) && <Typography color="text.secondary">正在更新任务状态</Typography>}
      {job.status === 'succeeded' && docId && <SourceButton to={recordPath('documents', docId)}>查看资料</SourceButton>}
      {reportId && <SourceButton to={recordPath('evaluation-reports', reportId)}>查看评测报告</SourceButton>}
      {originalId && <SourceButton to={recordPath('jobs', originalId)}>查看原失败任务</SourceButton>}
      {job.type === 'knowledge_organization' && <SourceButton to={recordPath('organization-jobs', job.id)}>查看整理明细</SourceButton>}
    </Panel>
    {['knowledge_rebuild', 'overall_evaluation'].includes(job.type) && <JobItems key={job.id} job={job} />}
    {job.type === 'knowledge_ingestion' && job.status === 'failed' && <IngestionRetry key={job.id} job={job} canWrite={canWrite} />}
    <OtherRetry key={job.id} job={job} canWrite={canWrite} refetch={refetch} />
  </>;
}

export function JobShow() {
  return <RecordPage resource="jobs" title="任务详情" fields={jobFields}
    queryOptions={{ refetchInterval: (query) => active(query.state.data) ? 2000 : false }}>
    {(job, { error, isFetching, refetch }) => <JobResult job={job} canWrite={!error && !isFetching} refetch={refetch} />}
  </RecordPage>;
}
