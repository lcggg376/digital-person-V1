import { useState } from 'react';
import { Alert, Button, LinearProgress, Stack, Typography } from '@mui/material';
import {
  BooleanInput, CheckboxGroupInput, SelectInput, TextInput, Title, TopToolbar, required,
  useDataProvider, useGetList, useGetMany, useGetOne, useListContext, useNotify,
} from 'react-admin';
import { useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { ActionFeedback, ManagedForm, writeResultUnknown } from './forms.jsx';
import { editPath, listPath, listWithFilter, queryPath, recordPath, withCurrent } from './routes.js';
import {
  BackButton, Panel, ReadProblem, Readout, RecordPage, ResourceList, SourceButton, SourceReference,
  field, statusField,
} from './workspace.jsx';

const choices = (labels) => Object.entries(labels).map(([id, name]) => ({ id, name }));
const documentFilter = <TextInput key="document_id" source="document_id" label="资料 ID" alwaysOn />;
const topicFields = [field('name', '主题名称'), field('document_id', '归属资料'), field('enabled', '启用')];
const organizationFields = [field('id', '整理任务号'), field('document_id', '资料'), statusField(),
  field('completed_batches', '已完成批次', undefined, true), field('incomplete_batches', '未完成批次', undefined, true), field('message', '说明', undefined, true)];
const suggestionFields = [field('title', '标题'), field('kind', '类型'), field('document_id', '资料'), statusField(),
  { ...statusField('verification_status', '核验状态'), disableSort: true }];

function RelatedCreateButton({ resource, label }) {
  const { filterValues } = useListContext();
  return filterValues?.document_id ? <SourceButton to={queryPath(`${listPath(resource)}/create`, { document_id: filterValues.document_id })}>{label}</SourceButton> : null;
}

export function TopicsList() {
  return <ResourceList resource="learning-topics" title="资料主题" fields={topicFields} filters={[documentFilter]}
    actions={<TopToolbar><RelatedCreateButton resource="learning-topics" label="登记主题" /></TopToolbar>} />;
}

export function TopicShow() {
  return <RecordPage resource="learning-topics" title="资料主题详情" fields={topicFields} actions={(topic) => <>
    <SourceButton to={editPath('learning-topics', topic.id)}>改名或启停</SourceButton>
    <SourceButton to={recordPath('documents', topic.document_id)}>查看资料</SourceButton>
  </>} />;
}

function TopicForm({ documentId, topic, refetch, stale }) {
  const location = useLocation();
  const navigate = useNavigate();
  const provider = useDataProvider();
  const notify = useNotify();
  const [defaults] = useState(topic);
  return <Panel title={topic ? '修改资料主题' : '登记资料主题'}>
    <ManagedForm defaults={defaults} disabled={stale} replayable={!topic} reconcile={refetch} send={async ({ name, enabled }, key) => {
      const params = topic ? { id: topic.id, data: { name, enabled } } : {
        data: { document_id: documentId, name }, meta: { idempotencyKey: key },
      };
      return (await provider[topic ? 'update' : 'create']('learning-topics', params)).data;
    }} accepted={(record) => {
      notify('资料主题已保存');
      navigate(recordPath('learning-topics', record.id), { replace: !topic, state: location.state });
    }}>
      <TextInput source="name" label="主题名称" validate={required('请输入主题名称')} fullWidth />
      {topic && <BooleanInput source="enabled" label="启用主题" />}
    </ManagedForm>
  </Panel>;
}

export function TopicCreate() {
  const [search] = useSearchParams();
  const id = search.get('document_id');
  return <Stack spacing={2}>
    <Title title="登记资料主题" />
    <TopToolbar><BackButton fallback={listPath('documents')} /></TopToolbar>
    {id ? <TopicForm documentId={id} /> : <Alert severity="info">请从资料详情进入该资料的主题列表，再登记主题。</Alert>}
  </Stack>;
}

export function TopicEdit() {
  return <RecordPage resource="learning-topics" title="修改资料主题" fields={[field('document_id', '归属资料')]}>
    {(topic, { refetch, error, isFetching }) => <TopicForm key={topic.id} topic={topic} stale={Boolean(error) || isFetching} refetch={async () => {
      const latest = await refetch();
      if (latest.error) throw latest.error;
    }} />}
  </RecordPage>;
}

export function OrganizationList() {
  return <ResourceList resource="organization-jobs" title="知识整理任务" fields={organizationFields}
    filters={[documentFilter, <SelectInput key="status" source="status" label="状态" alwaysOn
      choices={choices({ queued: '排队', running: '处理中', succeeded: '成功', failed: '失败', stopped: '已停止' })} />]}
    actions={<TopToolbar><RelatedCreateButton resource="organization-jobs" label="发起整理" /></TopToolbar>} />;
}

function OrganizationForm({ id }) {
  const chapters = useGetOne('document-chapters', { id }, { retry: false });
  const provider = useDataProvider();
  const navigate = useNavigate();
  const location = useLocation();
  const notify = useNotify();
  if (chapters.isPending) return <LinearProgress aria-label="正在读取整理范围" />;
  if (chapters.error) return <ReadProblem error={chapters.error} onRetry={chapters.refetch} />;
  const scopes = [{ id: 'whole', name: '整份资料' }, ...chapters.data.items.filter(({ available }) => available !== false).map((item) => ({ id: item.id, name: item.title }))];
  return <ManagedForm defaults={{ scope: 'whole' }} allowPristine replayable label="发起整理"
    send={async ({ scope }, key) => (await provider.create('organization-jobs', {
      data: { document_id: id, chapter_id: scope === 'whole' ? null : scope }, meta: { idempotencyKey: key },
    })).data}
    accepted={(job) => {
      notify('整理任务已受理');
      navigate(recordPath('organization-jobs', job.id), { replace: true, state: location.state });
    }}>
    <SelectInput source="scope" label="整理范围" choices={scopes} validate={required('请选择整理范围')} />
  </ManagedForm>;
}

export function OrganizationCreate() {
  const [search] = useSearchParams();
  const id = search.get('document_id');
  return <Stack spacing={2}><Title title="发起知识整理" />
    <TopToolbar><BackButton fallback={listPath('documents')} /></TopToolbar>
    <Panel title="发起知识整理">{id ? <OrganizationForm id={id} /> : <Alert severity="info">请从可检索资料的详情发起整理。</Alert>}</Panel>
  </Stack>;
}

function OrganizationStop({ job, refetch, stale }) {
  const provider = useDataProvider();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const [success, setSuccess] = useState(null);
  const unknown = writeResultUnknown(error);
  const stop = async () => {
    setBusy(true);
    setError(null);
    try {
      await provider.stopOrganization(job.id);
      setSuccess('已确认停止请求');
      await refetch();
    }
    catch (failure) { setError(failure); }
    finally { setBusy(false); }
  };
  return <Panel title="任务操作">
    <Button onClick={stop} disabled={busy || stale || unknown || Boolean(success)}>停止整理</Button>
    <ActionFeedback error={error} unknown={unknown} success={success} retryRead={async () => {
      const latest = await refetch();
      if (!latest.error) setError(null);
    }} />
  </Panel>;
}

const organizing = (job) => ['queued', 'running'].includes(job?.status);

export function OrganizationShow() {
  return <RecordPage resource="organization-jobs" title="知识整理任务详情" fields={organizationFields}
    queryOptions={{ refetchInterval: (query) => organizing(query.state.data) ? 2000 : false }}
    actions={(record) => <SourceButton to={listWithFilter('organization-suggestions', { document_id: record.document_id })}>查看整理建议</SourceButton>}>
    {(job, query) => <>
      <Panel title="整理批次">
        {(job.batches ?? []).map((batch, index) => <Stack key={batch.id ?? batch.batch ?? index} spacing={1}>
          <Readout record={batch} fields={[field('batch', '批次'), statusField(), field('stage', '失败阶段'), field('message', '说明'), field('reason', '原因')]} />
          {(batch.sources ?? []).map((source) => <SourceReference key={source.block_id}
            source={{ parse_version: job.parse_version, ...source }} fallbackDocumentId={job.document_id} />)}
        </Stack>)}
        {!job.batches?.length && <Typography color="text.secondary">暂无分批结果</Typography>}
      </Panel>
      {organizing(job) && <OrganizationStop key={job.id} job={job} refetch={query.refetch}
        stale={Boolean(query.error) || query.isFetching} />}
    </>}
  </RecordPage>;
}

export function SuggestionsList() {
  return <ResourceList resource="organization-suggestions" title="知识整理建议" fields={suggestionFields}
    filters={[documentFilter, <SelectInput key="status" source="status" label="审核状态" alwaysOn
      choices={choices({ pending: '待审核', accepted: '已确认', rejected: '已拒绝' })} />]} />;
}

function SuggestionReview({ suggestion, refetch, stale }) {
  const provider = useDataProvider();
  const notify = useNotify();
  const [mode, setMode] = useState(null);
  const [saving, setSaving] = useState(false);
  const [saved, setSaved] = useState(false);
  const [error, setError] = useState(null);
  const [defaults] = useState(() => ({
    ...suggestion,
    evidence_ids: (suggestion.sources ?? []).filter(({ available, supports_content }) => available !== false && supports_content)
      .map(({ block_id }) => block_id),
  }));
  const isClassification = suggestion.kind === 'classification';
  const isRelation = suggestion.kind === 'relation';
  const evidence = (suggestion.sources ?? []).filter(({ available, block_id }) => available !== false && block_id);
  const endpointIds = [suggestion.relation?.from, suggestion.relation?.to].filter(Boolean);
  const endpoints = useGetMany('organization-suggestions', { ids: endpointIds }, {
    enabled: isRelation && endpointIds.length > 0, retry: false,
  });
  const canConfirmRelation = !isRelation || (
    endpoints.data?.length === 2 && endpoints.data.every((entry) => entry.status === 'accepted')
  );
  const points = useGetList('organization-suggestions', { filter: { document_id: suggestion.document_id, status: 'accepted' }, pagination: { page: 1, perPage: 100 } }, {
    enabled: mode === 'edit' && isRelation, retry: false,
  });
  const pointChoices = (points.data ?? []).filter(({ kind }) => kind === 'point').map(({ id, title }) => ({ id, name: title }));

  const reload = async () => {
    const latest = await refetch();
    if (latest.error) throw latest.error;
  };
  const review = (data) => provider.update('organization-suggestions', { id: suggestion.id, data });
  const finished = async () => {
    setMode(null);
    setSaved(true);
    notify('审核结果已保存');
    await refetch();
  };
  const apply = async (action) => {
    setError(null);
    setSaving(true);
    try { await review({ action }); await finished(); }
    catch (failure) { setError(failure); }
    finally { setSaving(false); }
  };
  if (saved) return <Alert severity="success">审核结果已保存</Alert>;

  const verified = suggestion.verification_status !== 'unverified';
  const unknown = writeResultUnknown(error);
  const blocked = stale || saving || unknown || error?.status === 409;
  if (mode === 'edit') {
    return <Panel title="修改并确认建议">
      {points.error && <ReadProblem error={points.error} onRetry={points.refetch} />}
      <ManagedForm defaults={defaults} reconcile={reload}
        label="修改并确认" disabled={stale || isRelation && (points.isPending || Boolean(points.error))}
        send={(values) => review({
          action: 'edit', title: values.title, body: values.body, personal_note: values.personal_note,
          evidence_ids: values.evidence_ids ?? [],
          ...(isClassification && { classification: values.classification }),
          ...(isRelation && { relation: { type: values.relation?.type, from: values.relation?.from, to: values.relation?.to } }),
        })} accepted={finished}>
        <TextInput source="title" label="标题" fullWidth validate={required('请输入标题')} />
        {!isClassification && <TextInput source="body" label="内容" fullWidth multiline />}
        {isClassification && ['subject', 'course', 'topic'].map((name, index) => <TextInput key={name} source={`classification.${name}`} label={['学科', '课程', '主题'][index]} />)}
        {isRelation && <>
          <SelectInput source="relation.type" label="关系类型" choices={choices({ prerequisite: '前置', contains: '包含', related: '相关' })} />
          <SelectInput source="relation.from" label="起点" choices={pointChoices} />
          <SelectInput source="relation.to" label="终点" choices={pointChoices} />
        </>}
        <TextInput source="personal_note" label="个人补充" fullWidth multiline />
        {evidence.length > 0 && <CheckboxGroupInput source="evidence_ids" label="保留的原文依据"
          choices={evidence.map((source) => ({ id: source.block_id, name: source.quote ?? source.text ?? source.block_id }))} />}
      </ManagedForm>
      <Button onClick={() => setMode(null)}>返回建议</Button>
    </Panel>;
  }
  return <Panel title="审核操作">
    {!verified && <Alert severity="info">建议尚未通过原文核验，仅可拒绝。</Alert>}
    {verified && !canConfirmRelation && <Alert severity="info">确认关系前，两端知识点都须已确认。可修改关系或拒绝。</Alert>}
    <Stack direction="row" spacing={1}>
      {verified && <><Button disabled={blocked || !canConfirmRelation} onClick={() => apply('accept')}>确认</Button>
        <Button disabled={blocked} onClick={() => setMode('edit')}>修改并确认</Button></>}
      <Button color="error" disabled={blocked} onClick={() => apply('reject')}>拒绝</Button>
    </Stack>
    <ActionFeedback error={error} unknown={unknown} retryRead={async () => {
      const latest = await refetch();
      if (!latest.error) setError(null);
    }} />
  </Panel>;
}

export function SuggestionShow() {
  return <RecordPage resource="organization-suggestions" title="整理建议详情" fields={suggestionFields}
    actions={(record) => <SourceButton to={listWithFilter('audit-events', { object_id: record.id })}>查看操作审计</SourceButton>}>
    {(record, { error, isFetching, refetch }) => <>
      <Panel title="整理内容"><Readout record={record} fields={[
        field('body', '建议正文'), field('classification', '建议分类'), field('relation', '知识关系'), field('personal_note', '个人补充'),
      ]} />
        {(record.sources ?? []).map((source) => <SourceReference key={source.block_id}
          source={{ parse_version: record.parse_version, ...source }} fallbackDocumentId={record.document_id} />)}
      </Panel>
      {record.status === 'pending' && <SuggestionReview key={record.id} suggestion={record} refetch={refetch} stale={Boolean(error) || isFetching} />}
    </>}
  </RecordPage>;
}
