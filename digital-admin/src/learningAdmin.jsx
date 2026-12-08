import { useRef, useState } from 'react';
import { Alert, Box, Button, Chip, Divider, LinearProgress, MenuItem, Stack, TextField, Tooltip, Typography } from '@mui/material';
import { Confirm, SelectInput, TextInput, Title, useDataProvider, useGetList, useGetOne, useNotify } from 'react-admin';
import { useSearchParams } from 'react-router-dom';
import { listWithFilter, queryPath, recordPath } from './routes.js';
import { Panel, ReadProblem, Readout, RecordPage, ResourceList, SourceButton, SourceReference, field } from './workspace.jsx';

const answerStates = { unanswered: '待作答', pending_review: '待评阅', graded: '已评阅', skipped: '已跳过' };
const phaseNames = { not_started: '尚未开始', study: '学习中', assessment: '考核中', completed: '已完成' };
const answerChoices = Object.entries(answerStates).map(([id, name]) => ({ id, name }));
const originNames = { agent: '智能体生成', manual: '人工维护' };

// Keep the original timestamp available while presenting a readable local date.
export function LearningTime({ value }) {
  if (!value) return '—';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return <span>{value}</span>;
  return <Tooltip title={value}><Typography component="time" dateTime={value} variant="body2" sx={{ color: 'text.secondary', whiteSpace: 'nowrap', fontVariantNumeric: 'tabular-nums' }}>
    {new Intl.DateTimeFormat('zh-CN', { year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false }).format(date)}
  </Typography></Tooltip>;
}

export function LearningPhase({ value }) {
  if (!value) return '—';
  const label = phaseNames[value] ?? '未知';
  const tones = {
    not_started: { backgroundColor: '#f1f4f8', color: '#536984' },
    study: { backgroundColor: '#e7f0fc', color: '#2958b8' },
    assessment: { backgroundColor: '#e7f0fc', color: '#2958b8' },
    completed: { backgroundColor: '#dcf2ec', color: '#166354' },
  };
  return <Tooltip title={value}><Chip size="small" label={label} sx={{ fontWeight: 600, ...tones[value] }} /></Tooltip>;
}

function Label({ value, choices }) {
  return value ? <Tooltip title={value}><span>{choices[value] ?? '未知'}</span></Tooltip> : '—';
}

const status = (record) => <Label value={record.status} choices={answerStates} />;
const questionFields = [
  field('document_name', '资料'), field('stage_title', '学习阶段', undefined, true),
  field('question_type', '题型'), field('text', '题目', (record) => (
    <Tooltip title={record.text ?? ''}><Typography noWrap sx={{ maxWidth: { xs: 130, md: 350 } }} variant="body2">{record.text}</Typography></Tooltip>
  ), true),
  field('status', '作答状态', status),
];
const progressFields = [
  field('document_name', '资料'),
  field('phase', '学习环节', (record) => <LearningPhase value={record.phase} />, true),
  field('graded_count', '已评阅题数', undefined, true), field('mark', '掌握标记'),
  field('last_learning_at', '最近学习时间', (record) => <LearningTime value={record.last_learning_at} />),
];

export const QuestionsList = () => <ResourceList
  resource="questions" title="题目与答案" fields={questionFields} sort={{ field: 'updated_at', order: 'DESC' }}
  filters={[<TextInput key="document_id" source="document_id" label="资料标识" />,
    <SelectInput key="status" source="status" label="作答状态" choices={answerChoices} alwaysOn />]}
/>;

function QuestionBody({ record }) {
  return <Stack spacing={1.4}>
    <Typography variant="subtitle1" sx={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{record.text}</Typography>
    <Readout record={record} fields={[
      field('status', '作答状态', status), field('answer', '用户作答'),
      ...(record.status === 'graded' ? [
        field('rating', '判定'), field('feedback', '评阅反馈'), field('reason', '理由'),
        field('reference_answer', '参考答案'), field('review_advice', '复习建议'),
        field('material_explanation', '考题知识点说明'), field('source_explanation', '来源说明'),
      ] : []),
    ]} />
    {(record.sources ?? []).map((source, index) => <SourceReference key={source.block_id ?? index}
      source={source} fallbackDocumentId={record.document_id} />)}
  </Stack>;
}

export const QuestionShow = () => <RecordPage
  resource="questions" title="题目与答案详情" fields={questionFields.filter(({ source }) => !['text', 'status'].includes(source))}
  actions={(record) => <SourceButton to={recordPath('learning-records', record.record_id)}>查看学习记录</SourceButton>}>
  {(record) => <Panel title="题目与作答"><QuestionBody record={record} /></Panel>}
</RecordPage>;

function UnitQuestions({ record }) {
  const [page, setPage] = useState(1);
  const questions = useGetList('questions', {
    pagination: { page, perPage: 8 }, sort: { field: 'updated_at', order: 'DESC' },
    filter: { document_id: record.id, parse_version: record.parse_version, include_answers: true },
  }, { retry: false });
  return <Panel title="本学习单元的题目与答案">
    {questions.isPending && <LinearProgress aria-label="正在读取题目" />}
    {questions.error && <ReadProblem error={questions.error} onRetry={questions.refetch} />}
    {questions.total === 0 && <Alert severity="info">本学习单元暂无已出题目。</Alert>}
    {questions.data?.map((question, index) => <Box key={question.id} sx={{ p: { xs: 2, sm: 2.5 }, border: '1px solid', borderColor: 'divider', borderRadius: 2, bgcolor: 'background.default' }}>
      <Typography variant="overline" color="text.secondary" sx={{ fontWeight: 700, letterSpacing: '0.06em' }}>题目 {String((page - 1) * 8 + index + 1).padStart(2, '0')}</Typography>
      <QuestionBody record={question} />
    </Box>)}
    {(questions.total > 8 || page > 1) && <Stack direction="row" spacing={1} alignItems="center">
      <Button onClick={() => setPage(page - 1)} disabled={page === 1}>上一页</Button>
      <Typography variant="body2">第 {page} 页</Typography>
      <Button onClick={() => setPage(page + 1)} disabled={page * 8 >= questions.total}>下一页</Button>
    </Stack>}
  </Panel>;
}

export const ProgressDetail = () => <RecordPage resource="learning-progress" title="学习进度详情" fields={progressFields}
  actions={(record) => <>
    {record.record_id && <SourceButton to={recordPath('learning-records', record.record_id)}>查看最近记录</SourceButton>}
    <SourceButton to={listWithFilter('learning-records', { document_id: record.id })}>查看同资料历史</SourceButton>
    <SourceButton to={queryPath('/admin/learning-plans', { documentId: record.id })}>查看学习计划</SourceButton>
  </>}>
  {(record) => <>
    <Panel title="判定分布与复盘"><Readout record={record} fields={[
      field('distribution', '判定分布', ({ distribution }) => Object.entries(distribution ?? {}).map(([label, count]) => `${label} ${count} 题`).join('、')),
      field('review', '复盘或复习建议'),
    ]} /></Panel>
    <UnitQuestions record={record} key={record.id} />
  </>}
</RecordPage>;

const readingFields = { title: ['标题', 100], text: ['学习任务', 600], goal: ['分项目标', 240], check: ['理解检查', 200] };
const editableReading = (item) => Object.fromEntries(Object.keys(readingFields).map((key) => [key, item[key] ?? '']));
const planBase = (record) => ({ parse_version: record.parse_version, record_id: record.record_id, revision: record.revision });

function CurrentPlan({ record }) {
  return <Panel title="当前学习计划">
    {!record.plan ? <Alert severity="info">本学习单元尚无学习计划。</Alert> : <>
      <Readout record={record} fields={[
        field('source', '计划来源', (item) => <Label value={item.source} choices={originNames} />),
        field('goal', '总目标', (item) => item.plan.goal || '—'),
        field('updated_at', '最近更新', (item) => item.updated_at ? new Date(item.updated_at).toLocaleString('zh-CN') : '—'),
      ]} />
      {(record.plan.readings ?? []).map((reading, index) => <Box key={index}>
        <Divider sx={{ my: 1.5 }} />
        <Typography variant="subtitle1">{reading.title}</Typography>
        <Readout record={reading} fields={Object.entries(readingFields).filter(([key]) => key !== 'title')
          .map(([key, [label]]) => field(key, label))} />
        {reading.source && <SourceReference source={reading.source} fallbackDocumentId={record.id} />}
      </Box>)}
    </>}
  </Panel>;
}

function PlanWorkspace({ identity }) {
  const provider = useDataProvider();
  const notify = useNotify();
  const plan = useGetOne('learning-plans', { id: identity }, { retry: false });
  const [goal, setGoal] = useState(null);
  const [draft, setDraft] = useState(null);
  const [confirm, setConfirm] = useState(false);
  const [busy, setBusy] = useState('');
  const [error, setError] = useState(null);
  const saveKey = useRef(null);
  if (plan.isPending) return <LinearProgress aria-label="正在读取当前学习计划" />;
  if (plan.error && !plan.data) return <ReadProblem error={plan.error} onRetry={plan.refetch} />;
  const record = plan.data;
  const objective = goal ?? record.plan?.goal ?? '';
  const route = `/learning-plans/${encodeURIComponent(record.id)}`;
  const valid = draft?.goal.trim() && draft.readings.length && draft.readings.every((item) => item.title.trim() && item.text.trim());

  function preview(plan, base, agentId = null) {
    setDraft({ goal: plan.goal, readings: plan.readings.map(editableReading), base, agentId });
    saveKey.current = null;
  }

  async function generate() {
    setBusy('draft');
    setError(null);
    try {
      const result = await provider.request(`${route}/draft`, {
        method: 'POST', key: crypto.randomUUID(), data: { ...planBase(record), goal: objective.trim() },
      });
      preview(result.plan, planBase(result), result.id);
    } catch (problem) { setError(problem); }
    finally { setBusy(''); }
  }

  function editDraft(update) {
    saveKey.current = null;
    setDraft(update);
  }

  async function save() {
    setBusy('save');
    setConfirm(false);
    setError(null);
    saveKey.current ??= crypto.randomUUID();
    try {
      await provider.request(route, {
        method: 'PUT', key: saveKey.current,
        data: { ...draft.base, goal: draft.goal, readings: draft.readings, draft_id: draft.agentId },
      });
      setDraft(null);
      setGoal(null);
      await plan.refetch();
      notify('学习计划已保存', { type: 'success' });
    } catch (problem) { setError(problem); }
    finally { setBusy(''); }
  }

  const stale = error?.status === 409 || Boolean(plan.error);
  return <Stack spacing={2}>
    {plan.error && <ReadProblem error={plan.error} onRetry={plan.refetch} hasData />}
    <CurrentPlan record={record} />
    <Panel title="生成学习计划草案">
      <TextField label="学习目标" value={objective} onChange={(event) => setGoal(event.target.value)}
        fullWidth multiline slotProps={{ htmlInput: { maxLength: 1500 } }} disabled={Boolean(busy)} />
      <Stack direction="row" spacing={1}>
        <Button variant="contained" onClick={generate} disabled={!!busy || stale || !objective.trim()}>
          {busy === 'draft' ? '智能体正在拟定' : '让智能体生成草案'}
        </Button>
        {record.plan && <Button disabled={!!busy || stale} onClick={() => preview({ ...record.plan, goal: objective }, planBase(record))}>调整当前计划</Button>}
      </Stack>
      {busy === 'draft' && <LinearProgress aria-label="正在生成学习计划草案" />}
      {error && <Alert severity="error" action={error.status === 409 && <Button color="inherit" onClick={async () => {
        const latest = await plan.refetch();
        if (!latest.error) { setError(null); setDraft(null); }
      }}>重新读取计划</Button>}>{error.message ?? '学习计划操作失败'}</Alert>}
    </Panel>
    {draft && <Panel title="预览与调整草案">
      <TextField label="计划目标" value={draft.goal} disabled={!!busy} fullWidth
        slotProps={{ htmlInput: { maxLength: 1500 } }} onChange={(event) => editDraft({ ...draft, goal: event.target.value })} />
      {draft.readings.map((reading, index) => <Stack key={index} spacing={1.5}>
        <Typography variant="subtitle2">第 {index + 1} 项学习任务</Typography>
        {Object.entries(readingFields).map(([name, [label, maxLength]]) => <TextField key={name} label={label}
          value={reading[name]} disabled={!!busy} multiline={name === 'text'} fullWidth
          slotProps={{ htmlInput: { maxLength } }} onChange={(event) => editDraft({ ...draft, readings: draft.readings.map(
            (item, position) => position === index ? { ...item, [name]: event.target.value } : item
          ) })} />)}
      </Stack>)}
      <Stack direction="row" spacing={1}>
        <Button variant="contained" onClick={() => setConfirm(true)} disabled={!!busy || stale || !valid}>确认保存</Button>
        <Button onClick={() => setDraft(null)} disabled={!!busy}>取消草案</Button>
      </Stack>
      {busy === 'save' && <LinearProgress aria-label="正在保存学习计划" />}
    </Panel>}
    <Confirm isOpen={confirm} title="保存这份学习计划？" content="确认后，此计划将用于所选学习单元。"
      confirm="保存计划" cancel="继续调整" onConfirm={save} onClose={() => setConfirm(false)} />
  </Stack>;
}

export function LearningPlans() {
  const [search, setSearch] = useSearchParams();
  const [page, setPage] = useState(1);
  const units = useGetList('learning-progress', { pagination: { page, perPage: 50 }, sort: { field: 'document_name', order: 'ASC' } }, { retry: false });
  const selected = search.get('documentId') ?? units.data?.[0]?.id ?? '';
  return <Stack spacing={2}>
    <Title title="学习计划" />
    <Panel title="学习单元">
      {units.isPending && <LinearProgress aria-label="正在读取学习单元" />}
      {units.error && <ReadProblem error={units.error} onRetry={units.refetch} />}
      {units.total === 0 && <Alert severity="info">资料索引就绪后，可以为学习单元拟定计划。</Alert>}
      {!!units.data?.length && <TextField select label="选择学习单元" value={selected} fullWidth onChange={(event) => setSearch({ documentId: event.target.value })}>
        {selected && !units.data.some((unit) => unit.id === selected) && <MenuItem value={selected}>当前选中的学习单元</MenuItem>}
        {units.data.map((unit) => <MenuItem key={unit.id} value={unit.id}>{unit.document_name}</MenuItem>)}
      </TextField>}
      {(units.total > 50 || page > 1) && <Stack direction="row" spacing={1}>
        <Button disabled={page === 1} onClick={() => setPage(page - 1)}>上一页</Button>
        <Button disabled={page * 50 >= units.total} onClick={() => setPage(page + 1)}>下一页</Button>
      </Stack>}
    </Panel>
    {selected && <PlanWorkspace key={selected} identity={selected} />}
  </Stack>;
}
