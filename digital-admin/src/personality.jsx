import { useRef, useState } from 'react';
import { Alert, Box, Button, Stack, Tab, Tabs, Typography } from '@mui/material';
import { BooleanInput, CheckboxGroupInput, Confirm, FormDataConsumer, SelectInput, TextInput, required, useDataProvider, useGetOne, useNotify } from 'react-admin';
import { ManagedForm } from './forms.jsx';
import { Panel, ReadProblem, Readout, RecordPage, SourceButton, field } from './workspace.jsx';
import { listPath } from './routes.js';

const categories = { identity: '身份与来历', speech: '说话方式', boundary: '表达边界', learning: '学习陪伴' };
const scenes = { chat: '普通聊天', document_qa: '资料问答', self_study: '自学追问', study_intro: '学习开场', review: '复习建议' };
const allowed = {
  identity: ['chat', 'self_study', 'study_intro', 'review'],
  speech: Object.keys(scenes),
  boundary: Object.keys(scenes),
  learning: ['self_study', 'study_intro', 'review'],
};

function EntryForm({ snapshot, entry, reload, close, stale }) {
  const provider = useDataProvider();
  const notify = useNotify();
  const version = useRef(snapshot.version);
  const [readback, setReadback] = useState(null);
  const [defaults] = useState(() => ({
    category: entry?.category ?? 'speech', body: entry?.body ?? '', enabled: entry?.enabled ?? true,
    scenes: entry?.scenes ?? [], banned_phrases: entry?.banned_phrases?.join('\n') ?? '',
  }));
  return <Panel title={entry ? '编辑人格条目' : '新增自定义条目'}>
    {readback && <Alert severity="info">已读取版本 {readback.version}。{readback.body ? `当前条目：${readback.body}` : '请核对后再提交。'}</Alert>}
    <ManagedForm defaults={defaults} disabled={stale} reconcile={async () => {
      const result = await reload();
      if (result.error) throw result.error;
      version.current = result.data.version;
      setReadback({ version: result.data.version, body: result.data.entries.find(({ id }) => id === entry?.id)?.body });
    }} send={(values) => {
      const category = entry?.category ?? values.category;
      const selected = (values.scenes ?? []).filter((scene) => allowed[category].includes(scene));
      const bannedPhrases = (values.banned_phrases ?? '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
      return provider.update('personality', { id: 'current', data: {
        version: version.current,
        ...(entry && { id: entry.id }), category, body: values.body, enabled: values.enabled,
        ...(entry?.preset ? {} : selected.length ? { scenes: selected } : {}),
        ...(category === 'boundary' && { banned_phrases: bannedPhrases }),
      } });
    }} accepted={async () => {
      notify('人格设定已保存');
      close();
      await reload();
    }}>
      <SelectInput source="category" label="类别" disabled={Boolean(entry)} choices={Object.entries(categories).map(([id, name]) => ({ id, name }))} />
      <TextInput source="body" label="设定正文" helperText="每条设定写一到三句话" multiline fullWidth validate={required('请输入设定正文')} />
      <BooleanInput source="enabled" label="启用" />
      <FormDataConsumer>{({ formData }) => {
        const category = entry?.category ?? formData.category ?? 'speech';
        return <>
          {!entry?.preset && category !== 'boundary' && <CheckboxGroupInput source="scenes" label="使用场景"
            choices={allowed[category].map((id) => ({ id, name: scenes[id] }))} />}
          {category === 'boundary' && <TextInput source="banned_phrases" label="禁用词句（一行一条）" fullWidth multiline />}
        </>;
      }}</FormDataConsumer>
    </ManagedForm>
    <Button onClick={close}>返回条目</Button>
  </Panel>;
}

function PersonalityEntries({ snapshot, refetch, stale }) {
  const [editing, setEditing] = useState(undefined);
  if (editing !== undefined) return <EntryForm key={editing?.id ?? 'new'}
    snapshot={snapshot} entry={editing} close={() => setEditing(undefined)} reload={refetch} stale={stale} />;
  return <Panel title="人格条目">
    <Button disabled={stale} onClick={() => setEditing(null)}>新增自定义条目</Button>
    {snapshot.entries?.map((entry) => <Stack spacing={1} key={entry.id}>
      <Typography variant="subtitle2">{entry.title ?? categories[entry.category]}</Typography>
      <Readout record={entry} fields={[
        field('body', '设定正文'), field('enabled', '已启用'),
        field('scenes', '使用场景', ({ scenes: entries }) => entries?.map((scene) => scenes[scene] ?? scene).join('、')),
      ]} />
      <Button disabled={stale} onClick={() => setEditing(entry)}>编辑此条目</Button>
    </Stack>)}
  </Panel>;
}

function Preview({ version }) {
  const [expanded, setExpanded] = useState(false);
  const [mode, setMode] = useState('teaching');
  const query = useGetOne('personality-preview', { id: 'current', meta: { version } }, {
    enabled: expanded, retry: false,
  });
  return <Panel title="注入预览">
    <Button onClick={() => setExpanded(!expanded)}>{expanded ? '收起预览' : '查看注入后的提示词'}</Button>
    {expanded && <>
      <Tabs value={mode} onChange={(_, value) => setMode(value)} aria-label="人格注入场景">
        <Tab value="teaching" label="教学（自学追问）" />
        <Tab value="chat" label="闲聊" />
      </Tabs>
      {query.isPending && <Typography role="status">正在读取预览</Typography>}
      {query.error && <ReadProblem error={query.error} onRetry={query.refetch} />}
      {query.data && <Box component="pre" lang="zh-CN" sx={{ m: 0, p: 2, bgcolor: 'action.hover',
        borderRadius: 2, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', maxHeight: 360, overflow: 'auto' }}>
        {query.data[mode]}
      </Box>}
    </>}
  </Panel>;
}

function PersonalityReset({ version, stale, reload }) {
  const provider = useDataProvider();
  const notify = useNotify();
  const [step, setStep] = useState(0);
  const [expected, setExpected] = useState(version);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const pending = useRef(false);
  const reset = async () => {
    if (pending.current) return;
    pending.current = true;
    setBusy(true);
    setError(null);
    try {
      await provider.request('/personality/current/reset', { method: 'POST', data: { confirmed: true, version: expected } });
      notify('已恢复默认人格');
    } catch (failure) {
      setError(failure);
    } finally {
      setStep(0);
      await reload();
      pending.current = false;
      setBusy(false);
    }
  };
  return <Stack spacing={1}>
    <Button color="warning" sx={{ alignSelf: 'flex-start' }} disabled={stale || busy} onClick={() => {
      setExpected(version); setError(null); setStep(1);
    }}>重置人格</Button>
    {error && <Alert severity="error">{error.message}</Alert>}
    <Confirm isOpen={step !== 0} loading={busy}
      title={step === 1 ? '恢复默认人格？' : '再次确认重置人格'}
      content={step === 1 ? '将恢复初始设定并移除当前自定义条目。' : '确认后，新的回合将使用默认人格。'}
      confirm={step === 1 ? '继续确认' : '确认恢复默认'} cancel="取消" confirmColor="warning"
      onConfirm={step === 1 ? () => setStep(2) : reset} onClose={() => { if (!busy) setStep(0); }} />
  </Stack>;
}

export function PersonalityShow() {
  return <RecordPage resource="personality" id="current" fallback="/admin/" title="人格设定"
    fields={[field('name', '角色'), field('version', '当前版本')]}
    actions={() => <SourceButton to={listPath('companion-assets')}>查看角色资源</SourceButton>}>
    {(snapshot, query) => <>
      <Preview version={snapshot.version} />
      <PersonalityEntries snapshot={snapshot} refetch={query.refetch} stale={Boolean(query.error) || query.isFetching} />
      <PersonalityReset version={snapshot.version} reload={query.refetch} stale={Boolean(query.error) || query.isFetching} />
    </>}
  </RecordPage>;
}
