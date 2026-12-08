import { useMemo, useRef, useState } from 'react';
import { Alert, Button, Stack, Typography } from '@mui/material';
import { Confirm, SelectInput, TextInput, Title, TopToolbar, useDataProvider, useGetList, useGetOne, useNotify, useRefresh } from 'react-admin';
import { ActionFeedback, writeResultUnknown } from './forms.jsx';
import { evaluationAction, moduleLabels } from './jobs.jsx';
import { LearningPhase, LearningTime } from './learningAdmin.jsx';
import { anchorKey, listPath, listWithFilter, recordPath, sourceAnchor } from './routes.js';
import {
  EnumValue, Panel, ReadProblem, Readout, RecordPage, ResourceList, SourceButton, SourceReference, Status,
  TextValue, field, statusField, statusLabels,
} from './workspace.jsx';

export function Dashboard() {
  const query = useGetOne('dashboard', { id: 'current' }, { retry: false });
  const { data, error, isPending, refetch } = query;
  return <Stack spacing={2}>
    <Title title="小七管理后台" />
    <Typography component="h1" variant="h5">仪表盘</Typography>
    {isPending && <Typography role="status">正在读取概况</Typography>}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} lastUpdated={query.dataUpdatedAt} />}
    {data && <>
      <Panel title="任务与故障">
        {(data.sections ?? []).map((section) => <Stack direction="row" alignItems="center" spacing={1} key={section.id}>
          <Typography>{section.label}</Typography>
          {section.status === 'unavailable' ? <Status value="unavailable" /> : <Typography>{section.count ?? '—'}</Typography>}
          {section.resource && <SourceButton to={listWithFilter(section.resource, section.filter ?? {})}>查看</SourceButton>}
        </Stack>)}
      </Panel>
      <Panel title="服务状态">
        {(data.services ?? []).map(({ id, label, status, detail }) => <Stack direction="row" alignItems="center" spacing={1} key={id}>
          <Typography>{label}</Typography><Status value={status} /><Typography>{detail}</Typography>
        </Stack>)}
        <SourceButton to={recordPath('runtime-health', 'current')}>打开运行体检</SourceButton>
      </Panel>
    </>}
  </Stack>;
}

const conversationFields = [field('title', '会话'), field('updated_at', '更新时间'), field('created_at', '创建时间')];

export const ConversationsList = () => <ResourceList resource="conversations" title="会话记录"
  sort={{ field: 'updated_at', order: 'DESC' }} fields={conversationFields.map((column) => ({ ...column, disableSort: true }))} />;

function citationsOf(turn) {
  if (Array.isArray(turn.citations)) return turn.citations;
  return Array.isArray(turn.sources) ? turn.sources : [];
}

const lostSourceStatuses = new Set(['missing', 'deleted', 'version_changed', 'invalid_location']);
const conversationText = [field('userText', '用户'), field('assistantText', '小七')];

function ConversationMessages({ record }) {
  const anchors = useMemo(() => (record.turns ?? []).flatMap(citationsOf)
    .flatMap((source) => sourceAnchor(source, record.learning_document_id) ?? []), [record.turns, record.learning_document_id]);
  const query = useGetList('conversation-source-status', { filter: { anchors } }, { enabled: anchors.length > 0, retry: false });
  const statuses = new Map(query.data?.map(({ id, status }) => [id, status]));
  const checking = anchors.length > 0 && (query.isPending || query.isFetching);
  const failed = !checking && (query.error || query.data?.some(({ status }) => status !== 'available' && !lostSourceStatuses.has(status)));
  return <Panel title="消息">
    {!record.turns?.length && <Typography>此会话没有消息</Typography>}
    {checking && <Typography role="status">正在核对原文来源</Typography>}
    {failed && <Alert severity="warning" action={<Button onClick={query.refetch}>重试核对</Button>}>部分原文来源暂时无法确认</Alert>}
    {(record.turns ?? []).map((turn, index) => <Stack key={turn.id ?? index} spacing={1}>
      <Typography variant="subtitle2">消息 {index + 1} <Status value={turn.status} /></Typography>
      <Readout record={turn} fields={conversationText} />
      {citationsOf(turn).map((source, sourceIndex) => {
        const anchor = sourceAnchor(source, record.learning_document_id);
        const status = anchor && statuses.get(anchorKey(anchor));
        if (status === 'available' && !checking && !query.error) return <SourceReference key={sourceIndex} source={anchor} />;
        return <Typography key={sourceIndex} variant="body2" color="text.secondary">
          {lostSourceStatuses.has(status) && !query.error ? '来源已失效' : anchor ? '原文来源待核对' : '原文位置不可用'}
        </Typography>;
      })}
    </Stack>)}
  </Panel>;
}

export const ConversationShow = () => <RecordPage resource="conversations" title="会话详情" fields={conversationFields}
  actions={(record) => record.learning_record_id && <SourceButton to={recordPath('learning-records', record.learning_record_id)}>查看学习记录</SourceButton>}>
  {(record) => <ConversationMessages record={record} />}
</RecordPage>;

const turnFields = [
  field('conversation_title', '所属会话', undefined, true), field('source', '输入方式', undefined, true),
  { ...statusField(), disableSort: true },
  field('createdAt', '回合时间', ({ createdAt }) => createdAt ? new Date(createdAt).toLocaleString('zh-CN') : '—', true),
];

export const ConversationTurnsList = () => <ResourceList resource="conversation-turns" title="会话记录" fields={[
  turnFields[0], field('userText', '用户输入', ({ userText }) => <Typography noWrap sx={{ maxWidth: 380 }}>{userText}</Typography>, true),
  ...turnFields.slice(1),
]} actions={<TopToolbar><SourceButton to={listPath('conversations')}>按会话查看</SourceButton></TopToolbar>} />;

export const ConversationTurnShow = () => <RecordPage resource="conversation-turns" title="回合详情" fields={turnFields}
  actions={(record) => <SourceButton to={recordPath('conversations', record.conversationId)}>查看完整会话</SourceButton>}>
  {(record) => <ConversationMessages record={{ ...record, turns: [record] }} />}
</RecordPage>;

const progressFields = [field('document_name', '资料'), field('phase', '学习环节', ({ phase }) => <LearningPhase value={phase} />, true), field('graded_count', '已评阅题数', undefined, true),
  field('mark', '掌握标记'), field('last_learning_at', '最近学习时间', ({ last_learning_at }) => <LearningTime value={last_learning_at} />)];
const learningFields = [field('document_name', '资料'), field('rules_version', '规则版本', undefined, true),
  field('phase', '环节', undefined, true), statusField(), field('updated_at', '更新时间')];

export const ProgressList = () => <ResourceList resource="learning-progress" title="学习进度" fields={progressFields} />;
export const ProgressShow = () => <RecordPage resource="learning-progress" title="学习进度详情" fields={progressFields}
  actions={(record) => <>
    {record.record_id && <SourceButton to={recordPath('learning-records', record.record_id)}>查看最近记录</SourceButton>}
    <SourceButton to={listWithFilter('learning-records', { document_id: record.document_id ?? record.id })}>查看同资料历史</SourceButton>
  </>}>
  {(record) => <Panel title="判定分布与复盘"><Readout record={record} fields={[field('distribution', '判定分布'), field('review', '复盘或复习建议')]} /></Panel>}
</RecordPage>;

export const LearningRecordsList = () => <ResourceList resource="learning-records" title="学习记录" fields={learningFields}
  filters={[<TextInput key="document_id" source="document_id" label="资料 ID" alwaysOn />]} />;

function Assessment({ assessment, documentId, title }) {
  const results = assessment.results ?? {};
  return <Panel title={title}>
    <Typography>已评阅 {assessment.graded_count ?? Object.keys(results).length} 题</Typography>
    {(assessment.questions ?? []).map((question) => {
      const answer = results[question.id] ?? results.find?.((item) => item.question_id === question.id);
      return <Stack key={question.id} spacing={1}>
        <Typography variant="subtitle2">{question.text ?? question.prompt ?? question.title ?? question.id}</Typography>
        <Readout record={{ ...question, ...answer }} fields={[
          field('answer', '用户作答'), field('rating', '判定'), field('result', '评阅结果'),
          field('feedback', '反馈'), field('reason', '理由'), field('reference_answer', '参考答案'),
          field('review_suggestion', '复习建议'),
        ]} />
        {(answer?.sources ?? (answer?.source ? [answer.source] : question.sources ?? [])).map((source, index) => <SourceReference key={source.block_id ?? index}
          source={source} fallbackDocumentId={documentId} />)}
      </Stack>;
    })}
  </Panel>;
}

export const LearningRecordShow = () => <RecordPage resource="learning-records" title="学习记录详情" fields={learningFields}>
  {(record) => {
    const state = record.state ?? record;
    return <>
      <Panel title="学习概览"><Readout record={state} fields={[field('summary', '摘要'), field('plan', '计划'), field('review', '复盘')]} /></Panel>
      {state.assessment && <Assessment assessment={state.assessment} documentId={record.document_id} title="已评阅题目" />}
      {(state.stages ?? []).filter((stage) => stage.assessment).map((stage, index) =>
        <Assessment key={stage.id ?? index} assessment={stage.assessment} documentId={record.document_id} title={stage.title ?? `第 ${index + 1} 阶段`} />)}
    </>;
  }}
</RecordPage>;

const cleanupFields = [field('display_name', '已删除资料'), field('document_id', '资料 ID', undefined, true), statusField(), field('cleanup_error', '清理错误', undefined, true)];
export const CleanupsList = () => <ResourceList resource="deletion-cleanups" title="删除清理" fields={cleanupFields}
  filters={[<SelectInput key="status" source="status" label="状态" alwaysOn choices={[
    { id: 'pending', name: '待清理' }, { id: 'failed', name: '清理失败' }, { id: 'completed', name: '已完成' },
  ]} />]} />;

function CleanupAction({ record, refetch, stale }) {
  const provider = useDataProvider();
  const notify = useNotify();
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(null);
  const [success, setSuccess] = useState(null);
  const unknown = writeResultUnknown(error);
  return <Panel title="清理处理">
    <Button disabled={pending || stale || unknown} onClick={async () => {
      setPending(true);
      setError(null);
      setSuccess(null);
      try {
        await provider.retryCleanup(record.document_id ?? record.id);
        setSuccess('已提交清理操作');
        notify('已提交清理操作');
        await refetch();
      }
      catch (failure) { setError(failure); }
      finally { setPending(false); }
    }}>重新清理</Button>
    <ActionFeedback error={error} unknown={unknown} success={success} retryRead={async () => {
      const latest = await refetch();
      if (!latest.error) setError(null);
    }} />
  </Panel>;
}

export const CleanupShow = () => <RecordPage resource="deletion-cleanups" title="删除清理详情" fields={cleanupFields}
  actions={() => <SourceButton to={listPath('documents')}>返回资料</SourceButton>}>
  {(record, { refetch, error, isFetching }) => ['failed', 'pending'].includes(record.status) && (
    <CleanupAction key={record.id} record={record} refetch={refetch} stale={Boolean(error) || isFetching} />
  )}
</RecordPage>;

export const HealthShow = () => <RecordPage resource="runtime-health" id="current" title="运行体检" fields={[field('checked_at', '体检时间')]}
  fallback="/admin/" actions={() => <><SourceButton to={listPath('runtime-turns')}>回合诊断</SourceButton><SourceButton to={listPath('backups')}>备份状态</SourceButton></>}>
  {(record) => <Panel title="服务状态">
    {(record.services ?? []).map((service) => <Stack key={service.id} direction="row" alignItems="center" spacing={2}>
      <Typography>{service.label}</Typography><Status value={service.status} /><Typography>{service.detail}</Typography>
    </Stack>)}
    <Readout record={record} fields={[field('models', '已配置模型'), field('latest_call', '最近实际调用', ({ latest_call: call }) => (
      call ? <Stack direction="row" spacing={1}><Status value={call.status} /><SourceButton to={recordPath('runtime-turns', call.turn_id)}>查看回合</SourceButton></Stack>
        : '近七天未采集到实际调用结果'
    ))]} />
  </Panel>}
</RecordPage>;

export const MoodShow = () => <RecordPage resource="mood" id="current" title="心情" fields={[field('comfort', '舒服度'), field('energy', '精力')]}
  fallback="/admin/">
  {(record) => <Panel title="最近情绪事件">
    {!record.events?.length && <Typography color="text.secondary">暂无带时间的情绪事件</Typography>}
    {record.events?.map((event) => <Readout key={event.id} record={event} fields={[
      field('delivered_at', '记录时间'), field('comfort', '舒服度'), field('energy', '精力'),
    ]} />)}
  </Panel>}
</RecordPage>;

function MemoryReset() {
  const provider = useDataProvider();
  const notify = useNotify();
  const refresh = useRefresh();
  const key = useRef();
  const pending = useRef(false);
  const [open, setOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const reset = async () => {
    if (pending.current) return;
    pending.current = true;
    setBusy(true);
    setError(null);
    try {
      key.current ??= crypto.randomUUID();
      const result = await provider.request('/memories/reset', { method: 'POST', key: key.current, data: { confirmed: true } });
      key.current = undefined;
      setOpen(false);
      notify(`已重置长期记忆，清除 ${result.removed} 条`);
      refresh();
    } catch (failure) {
      setError(failure);
      setOpen(false);
      if (!writeResultUnknown(failure)) key.current = undefined;
    } finally {
      pending.current = false;
      setBusy(false);
    }
  };
  return <Stack alignItems="flex-end" spacing={1}>
    <Button color="warning" onClick={() => setOpen(true)} disabled={busy}>{key.current ? '核对重置结果' : '重置长期记忆'}</Button>
    {error && <Alert severity="error">{writeResultUnknown(error) ? '重置结果待确认，可核对原请求。' : error.message}</Alert>}
    <Confirm isOpen={open} loading={busy} title="重置长期记忆？" confirm="确认重置" cancel="取消"
      content="清除当前长期记忆，取消未完成的记忆提炼。已有学习记录和心情保留。"
      confirmColor="warning" onConfirm={reset} onClose={() => { if (!busy) setOpen(false); }} />
  </Stack>;
}

const reportFields = [field('name', '报告'), field('job_id', '任务号'), field('source', '来源', ({ source }) => source === 'legacy' ? '既有报告' : '后台评测'), field('created_at', '生成时间')];
export const ReportsList = () => <ResourceList resource="evaluation-reports" title="评测报告" fields={reportFields}
  actions={<TopToolbar>{evaluationAction}</TopToolbar>} />;

const evaluationModes = { controlled: '受控模式', real: '真实模式' };
const modelSources = { fixture: '固定样例或受控替身', provider: '真实提供方', local: '本地模型' };
const modelStages = { retrieval: '检索', 'fixed-retrieval': '资料问答', agent: 'Agent', 'teaching-and-grading': '学习与评阅' };

function ReportModels({ models, legacyModel }) {
  if (!Array.isArray(models) || !models.length) return <TextValue value={legacyModel} />;
  return <Stack spacing={1}>
    {models.map(({ stage, model, source, mode, revision }, index) => (
      <Stack key={`${stage}:${index}`} direction="row" spacing={1} flexWrap="wrap">
        <Typography>{modelStages[stage] ?? stage}</Typography>
        <Typography>{model}{revision && ` / ${revision}`}</Typography>
        <Typography color="text.secondary">{modelSources[source] ?? source ?? modelSources[mode] ?? evaluationModes[mode] ?? mode}</Typography>
      </Stack>
    ))}
  </Stack>;
}

export const ReportShow = () => <RecordPage resource="evaluation-reports" title="评测报告详情" fields={reportFields}
  actions={(record) => record.job_id && <SourceButton to={recordPath('jobs', record.job_id)}>查看执行任务</SourceButton>}>
  {(record) => {
    const report = record.report ?? record;
    return <Panel title="模块与用例">
      {report.model_mode && <Typography>执行模式 {evaluationModes[report.model_mode] ?? report.model_mode}</Typography>}
      {Array.isArray(report.modules) && report.modules.map((module, index) => <Panel key={module.id ?? module.module ?? index}
        title={moduleLabels[module.module ?? module.id] ?? module.label ?? module.module ?? '模块'}>
        <Readout record={module} fields={[statusField(), field('execution_status', '执行状态'), field('outcome', '用例结论'),
          field('models', '模型与执行阶段', ({ models, model }) => <ReportModels models={models} legacyModel={model} />),
          field('fixtures', '固定样例', ({ fixtures, fixture }) => <TextValue value={fixtures ?? fixture} />),
          field('elapsed_ms', '耗时（毫秒）'), field('error', '执行错误'), field('error_detail', '错误详情'),
          field('manual_review', '待人工复核', ({ manual_review, requires_human_review }) => <TextValue value={manual_review ?? requires_human_review} />),
          field('events', '执行事件'), field('cases', '用例结果'), field('result', '模块报告')]} />
      </Panel>)}
      {(!Array.isArray(report.modules) || !report.modules.length) && <TextValue value={report} />}
    </Panel>;
  }}
</RecordPage>;

const auditActions = {
  'document.update': '编辑资料', 'document.delete': '删除资料', 'deletion.cleanup': '清理已删除资料',
  'cleanup.retry': '重试删除清理', 'learning-topic.create': '新建学习主题', 'learning-topic.update': '编辑学习主题',
  'organization.submit': '提交知识整理', 'organization.stop': '停止知识整理', 'organization.review': '审核整理建议',
  'ingestion.submit': '提交资料入库', 'ingestion.retry': '重试资料入库', 'rebuild.submit': '重建资料索引',
  'evaluation.submit': '提交评测', 'memory_extract.retry': '重试记忆提炼', 'memory.reset': '重置长期记忆',
  'personality.update': '更新人格', 'personality.reset': '重置人格',
  'learning-plan.generate': '生成计划草案', 'learning-plan.save': '保存学习计划', 'health.probe': '运行深度探针',
};
const auditObjects = {
  documents: '资料', job: '后台任务', 'learning-topics': '学习主题', 'deletion-cleanups': '删除清理',
  'organization-jobs': '知识整理任务', 'organization-suggestions': '整理建议', personality: '人格',
  memory: '长期记忆', 'learning-plans': '学习计划', health: '项目健康',
};

export const simpleResources = {
  'companion-assets': { title: '角色资源', fields: [field('name', '资源'), field('kind', '类型'), field('path', '位置', undefined, true)] },
  memories: { title: '长期记忆', actions: <TopToolbar><MemoryReset /></TopToolbar>, fields: [field('body', '记忆', ({ body }) => <Typography noWrap sx={{ maxWidth: 420 }}>{body}</Typography>, true), field('kind', '类型'), field('recorded_at', '保存时间')],
    detail: [field('body', '记忆正文'), field('record_id', '来源记录'), field('source_id', '来源标识'), field('source_available', '来源可用'), field('deliveries', '回忆记录')] },
  'memory-jobs': { title: '记忆提炼', fields: [field('record_id', '学习记录'), statusField(), field('attempts', '尝试次数'), field('completed_at', '学习完成时间')],
    detail: [field('ready_at', '可执行时间'), field('source_available', '来源可用')] },
  'runtime-turns': { title: '回合诊断', fields: [field('id', '回合 ID'), field('mode', '模式'), statusField(), field('elapsed_ms', '耗时（毫秒）')],
    detail: [field('started_at', '开始时间'), field('steps', '阶段'), field('model_calls', '模型调用'), field('tool_calls', '工具调用'),
      field('input_tokens', '输入 Token'), field('output_tokens', '输出 Token'), field('usage_calls', '已采集用量调用数')] },
  'audit-events': { title: '审计日志', fields: [field('created_at', '时间'), field('actor', '操作人', () => '本机用户', true),
    field('action', '操作', ({ action }) => <EnumValue value={action} labels={auditActions} />),
    field('object_type', '对象类型', ({ object_type: type }) => <EnumValue value={type} labels={auditObjects} />),
    field('object_id', '对象标识'), statusField('status', '结果'), field('task_id', '任务号')],
    filters: [['object_id', '对象 ID'], ['action', '操作'], ['status', '结果'], ['task_id', '任务号']],
    detail: [field('request_id', '请求标识'), field('changed_fields', '变更字段'), field('fields', '明细')] },
  backups: { title: '备份状态', fields: [field('id', '备份'), field('created_at', '时间'), field('file_count', '文件数')],
    detail: [field('coverage', '覆盖范围'), field('schemas', '数据库结构')] },
};

const auditTargets = {
  documents: 'documents', job: 'jobs',
  'learning-topics': 'learning-topics', 'deletion-cleanups': 'deletion-cleanups',
  'organization-jobs': 'organization-jobs', 'organization-suggestions': 'organization-suggestions',
};

function AuditLinks({ record }) {
  const type = record.object_type;
  const target = record.action === 'document.delete' ? 'deletion-cleanups' : auditTargets[type];
  return <>
    {record.task_id && <SourceButton to={recordPath(type === 'organization-jobs' ? type : 'jobs', record.task_id)}>查看任务</SourceButton>}
    {record.object_id && target && <SourceButton to={recordPath(target, record.object_id)}>查看操作对象</SourceButton>}
    {type === 'personality' && <SourceButton to="/admin/personality/current">查看人格设定</SourceButton>}
    {type === 'memory' && <SourceButton to={listPath('memories')}>查看长期记忆</SourceButton>}
    {type === 'health' && <SourceButton to="/admin/runtime-health/current/show">查看项目健康</SourceButton>}
    {type === 'learning-plans' && <SourceButton to={listPath('learning-plans')}>查看学习计划</SourceButton>}
  </>;
}

export function simpleRoutes(resource, { title, fields, filters = [], detail = [], actions }) {
  function ListPage() {
    return <ResourceList resource={resource} title={title} fields={fields} actions={actions}
      filters={filters.map(([source, label]) => {
        const choices = source === 'action' ? auditActions : source === 'status' ? statusLabels : null;
        return choices ? <SelectInput key={source} source={source} label={label} alwaysOn
          choices={Object.entries(choices).map(([id, name]) => ({ id, name }))} />
          : <TextInput key={source} source={source} label={label} alwaysOn />;
      })} />;
  }
  function ShowPage() {
    return <RecordPage resource={resource} title={`${title}详情`} fields={[...fields, ...detail]} actions={(record) => <>
      {resource === 'memory-jobs' && record.record_id && <SourceButton to={recordPath('learning-records', record.record_id)}>查看学习记录</SourceButton>}
      {resource === 'memories' && record.record_id && record.source_available && <SourceButton to={recordPath('learning-records', record.record_id)}>查看来源记录</SourceButton>}
      {resource === 'runtime-turns' && record.conversation_id && <SourceButton to={recordPath('conversations', record.conversation_id)}>查看关联会话</SourceButton>}
      {resource === 'audit-events' && <AuditLinks record={record} />}
    </>} />;
  }
  return { list: ListPage, show: ShowPage };
}
