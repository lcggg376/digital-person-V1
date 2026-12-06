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

const jobLabels = { knowledge_ingestion: '知识摄取', knowledge_rebuild: '知识重建', overall_evaluation: '整体评测' };
const jobStatuses = {
  queued: '排队中', running: '运行中', succeeded: '成功', partially_succeeded: '部分成功', failed: '失败', cancelled: '已取消',
};
const choices = (labels) => Object.entries(labels).map(([id, name]) => ({ id, name }));
export const moduleLabels = { knowledge_pipeline: '知识管线', agent: 'Agent', learning: '学习', voice: '语音', personality: '人格' };
const active = (job) => job && ['queued', 'running'].includes(job.status);
const evaluationPath = () => queryPath('/admin/jobs/create', { type: 'overall_evaluation' });
export const evaluationAction = <SourceButton to={evaluationPath()}>发起整体评测</SourceButton>;
export const rebuildPath = () => queryPath('/admin/jobs/create', { type: 'knowledge_rebuild' });
export const ingestionPath = queryPath('/admin/jobs/create', { type: 'knowledge_ingestion' });

const jobFields = [
  field('id', '任务号'), field('type', '类型', ({ type }) => jobLabels[type] ?? type), statusField(),
  field('stage', '阶段', undefined, true), field('created_at', '创建时间'), field('updated_at', '最后更新时间'),
];

export function JobsList() {
  return <ResourceList resource="jobs" title="任务中心" fields={jobFields}
    filters={[
      <SelectInput key="type" source="type" label="任务类型" choices={choices(jobLabels)} alwaysOn />,
      <SelectInput key="status" source="status" label="状态" choices={choices(jobStatuses)} alwaysOn />,
    ]}
    sort={{ field: 'created_at', order: 'DESC' }}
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
  if (!(type in jobLabels)) return <Alert severity="error">未识别的任务类型。<SourceButton to={listPath('jobs')}>返回任务中心</SourceButton></Alert>;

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
          {type === 'knowledge_ingestion' && <FileInput source="file" label="本地资料" accept={accept}
            maxSize={20 * 1024 * 1024} validate={required('请选择资料文件')}>
            <FileField source="src" title="title" />
          </FileInput>}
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
    {total > perPage && <Pagination count={Math.ceil(total / perPage)} page={page} onChange={(_, next) => setPage(next)} />}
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

function JobResult({ job, canWrite }) {
  const location = useLocation();
  const result = job.result ?? {};
  const counters = job.progress ?? {};
  const reportId = result.report_id ?? job.report_id;
  const docId = result.document_id;
  const originalId = job.retry_of ?? location.state?.originalJobId;
  const error = job.error;
  return <>
    {error && <ActionFeedback error={{ message: error.message ?? error.reason ?? '任务未完成' }} />}
    <Panel title="执行结果">
      <Readout record={job} fields={[
        field('progress', '进度'), field('target', '目标'), field('result', '结果'),
      ]} />
      {Number.isInteger(counters.total) && <Typography>
        已完成 {counters.completed ?? (counters.succeeded ?? 0) + (counters.failed ?? 0)} / {counters.total}
        {Number.isInteger(counters.succeeded) && `，成功 ${counters.succeeded}`}
        {Number.isInteger(counters.failed) && `，失败 ${counters.failed}`}
      </Typography>}
      {active(job) && <Typography color="text.secondary">正在更新任务状态</Typography>}
      {job.status === 'succeeded' && docId && <SourceButton to={recordPath('documents', docId)}>查看资料</SourceButton>}
      {reportId && <SourceButton to={recordPath('evaluation-reports', reportId)}>查看评测报告</SourceButton>}
      {originalId && <SourceButton to={recordPath('jobs', originalId)}>查看原失败任务</SourceButton>}
    </Panel>
    {['knowledge_rebuild', 'overall_evaluation'].includes(job.type) && <JobItems key={job.id} job={job} />}
    {job.type === 'knowledge_ingestion' && job.status === 'failed' && <IngestionRetry key={job.id} job={job} canWrite={canWrite} />}
  </>;
}

export function JobShow() {
  return <RecordPage resource="jobs" title="任务详情" fields={jobFields}
    queryOptions={{ refetchInterval: (query) => active(query.state.data) ? 2000 : false }}>
    {(job, { error, isFetching }) => <JobResult job={job} canWrite={!error && !isFetching} />}
  </RecordPage>;
}
