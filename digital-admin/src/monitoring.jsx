import { useEffect, useRef, useState } from 'react';
import { Accordion, AccordionDetails, AccordionSummary, Alert, Box, Button, Card, CardContent, Chip, LinearProgress, Stack, Table, TableBody, TableCell, TableHead, TableRow, Typography, useTheme } from '@mui/material';
import ExpandMoreOutlined from '@mui/icons-material/ExpandMoreOutlined';
import { Title, useDataProvider, useGetList, useGetOne } from 'react-admin';
import { init, use } from 'echarts/core';
import { BarChart, LineChart, PieChart } from 'echarts/charts';
import { GridComponent, LegendComponent, TooltipComponent } from 'echarts/components';
import { CanvasRenderer } from 'echarts/renderers';
import { listPath, recordPath } from './routes.js';
import { Panel, ReadProblem, SourceButton } from './workspace.jsx';

use([BarChart, LineChart, PieChart, GridComponent, LegendComponent, TooltipComponent, CanvasRenderer]);

const count = new Intl.NumberFormat('zh-CN');
const yuan = new Intl.NumberFormat('zh-CN', { style: 'currency', currency: 'CNY', maximumFractionDigits: 6 });
const fullTime = new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', dateStyle: 'short', timeStyle: 'medium' });
const shortTime = new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit' });

const labels = {
  ok: '正常', warning: '需关注', unavailable: '不可用', failed: '失败', partially_succeeded: '部分成功',
  ready: '可检索', pending: '待处理', queued: '排队中', running: '处理中',
  succeeded: '成功', cancelled: '已取消',
};
const statusColors = { ok: 'success', ready: 'success', succeeded: 'success', warning: 'warning',
  unavailable: 'error', failed: 'error', partially_succeeded: 'warning', running: 'info', queued: 'info' };
const errorLabels = {
  MODEL_UNAVAILABLE: '模型调用失败', MODEL_TIMEOUT: '模型响应超时',
  KNOWLEDGE_TIMEOUT: '资料检索超时', KNOWLEDGE_VECTOR_UNAVAILABLE: '向量服务不可用',
  KNOWLEDGE_STORAGE: '资料库访问失败', failed: '执行失败', timeout: '执行超时',
  interrupted: '任务中断', invalid: '输入校验失败',
};

function StateBadge({ value }) {
  return <Chip size="small" title={value} label={labels[value] ?? '执行异常'} color={statusColors[value] ?? 'default'} variant="outlined" />;
}

function usePageVisibility() {
  const [visible, setVisible] = useState(() => document.visibilityState !== 'hidden');
  useEffect(() => {
    const check = () => setVisible(document.visibilityState !== 'hidden');
    document.addEventListener('visibilitychange', check);
    return () => document.removeEventListener('visibilitychange', check);
  }, []);
  return visible;
}

function useLocalTurnCount(checkedAt, visible) {
  const provider = useDataProvider();
  const [result, setResult] = useState(null);
  useEffect(() => {
    if (!visible || !checkedAt) return;
    const through = Date.parse(checkedAt);
    const offset = 8 * 60 * 60 * 1000;
    const day = 24 * 60 * 60 * 1000;
    const midnight = Math.floor((through + offset) / day) * day - offset;
    let current = true;
    provider.countLocalTurns(midnight, through).then((snapshot) => {
      if (current) setResult(Number.isInteger(snapshot?.total) ? snapshot.total : null);
    }).catch(() => { if (current) setResult(null); });
    return () => { current = false; };
  }, [provider, checkedAt, visible]);
  return result;
}

function Chart({ option, label }) {
  const element = useRef(null);
  const chart = useRef(null);
  useEffect(() => {
    const instance = init(element.current);
    chart.current = instance;
    const observer = new ResizeObserver(() => instance.resize());
    observer.observe(element.current);
    return () => {
      observer.disconnect();
      instance.dispose();
      chart.current = null;
    };
  }, []);
  useEffect(() => {
    chart.current?.setOption(option, { replaceMerge: ['series'], lazyUpdate: true });
  }, [option]);
  return <Box ref={element} role="img" aria-label={label} sx={{ width: '100%', height: 188, minWidth: 0 }} />;
}

function MonitorCard({ title, value, note, option, empty, action }) {
  return <Card variant="outlined" sx={{ minWidth: 0, height: '100%', borderColor: 'divider', boxShadow: '0 8px 24px rgba(36, 72, 120, 0.04)' }}>
    <CardContent sx={{ p: { xs: 2.5, md: 3 }, '&:last-child': { pb: { xs: 2.5, md: 3 } } }}>
      <Stack spacing={1.25}>
        <Stack direction="row" justifyContent="space-between" alignItems="center" gap={1} flexWrap="wrap">
          <Typography component="h2" variant="subtitle2" fontWeight={700} color="text.secondary">{title}</Typography>
          {action}
        </Stack>
        <Typography component="p" variant="h5" fontWeight={700} sx={{ letterSpacing: '-0.03em', color: 'text.primary' }}>{value}</Typography>
        <Typography component="p" variant="body2" color="text.secondary">{note}</Typography>
        {option ? <Chart option={option} label={`${title}图表`} /> :
          <Stack alignItems="center" justifyContent="center" sx={{ bgcolor: 'action.hover', borderRadius: 2, p: 2 }}>
            <Typography color="text.secondary" variant="body2" textAlign="center">{empty}</Typography>
          </Stack>}
      </Stack>
    </CardContent>
  </Card>;
}

function axisChart(theme, days, series, { min, max, whole = false } = {}) {
  const colors = theme.palette;
  const label = { color: colors.text.secondary, fontSize: 10 };
  return {
    animationDuration: 650,
    animationDurationUpdate: 450,
    textStyle: { fontFamily: theme.typography.fontFamily },
    color: [colors.primary.main, colors.success.main, colors.info.main],
    legend: { bottom: 0, itemWidth: 12, itemHeight: 7, textStyle: label },
    tooltip: { trigger: 'axis', renderMode: 'richText', confine: true },
    grid: { top: 15, bottom: 48, left: 53, right: 16 },
    xAxis: { type: 'category', data: days, axisLabel: { ...label, hideOverlap: true }, axisTick: { show: false } },
    yAxis: { type: 'value', min, max, minInterval: whole ? 1 : undefined,
      axisLabel: { ...label, formatter: (value) => Math.abs(value) >= 10000 ? `${(value / 10000).toFixed(1)}万` : value },
      splitLine: { lineStyle: { color: colors.divider, type: 'dashed' } } },
    series,
  };
}

const trend = (name, data) => ({ id: name, name, data, type: 'line', smooth: 0.35, symbolSize: 6, areaStyle: { opacity: 0.1 } });
const histogram = (name, data, stack) => ({ id: name, name, data, type: 'bar', stack, barMaxWidth: 20, itemStyle: { borderRadius: [4, 4, 0, 0] } });

function donut(theme, rows, names) {
  const colors = theme.palette;
  const tones = { queued: colors.primary.light, running: colors.info.main, ready: colors.success.main,
    succeeded: colors.success.main, failed: colors.error.main, partially_succeeded: colors.warning.main,
    cancelled: colors.text.disabled };
  return {
    animationDuration: 650,
    animationDurationUpdate: 450,
    textStyle: { fontFamily: theme.typography.fontFamily },
    tooltip: { trigger: 'item', renderMode: 'richText', confine: true,
      formatter: ({ name, value, data }) => `${name}：${count.format(value)}\n原值：${data.status}` },
    legend: { bottom: 0, type: 'scroll', itemWidth: 10, itemHeight: 8, textStyle: { fontSize: 10, color: colors.text.secondary } },
    series: [{ type: 'pie', id: 'status', radius: ['48%', '72%'], center: ['50%', '42%'], label: { show: false },
      data: rows.map(({ status, count: value }) => ({
        value, status, name: names[status] ?? labels[status] ?? '其他状态',
        itemStyle: { color: tones[status] ?? colors.primary.main, borderColor: colors.background.paper, borderWidth: 2 },
      })) }],
  };
}

function DashboardGrid({ data, localTurns }) {
  const theme = useTheme();
  const days = data.series.map(({ day }) => day.slice(5));
  const today = data.series.at(-1);
  const latency = [...data.series].reverse().find((item) => item.p95_ms != null);
  const cost = data.cost;
  const ready = data.knowledge.find(({ status }) => status === 'ready')?.count ?? 0;
  const tasks = data.tasks.filter(({ status }) => ['queued', 'running'].includes(status));
  const outstanding = tasks.reduce((sum, item) => sum + item.count, 0);
  const emotion = data.mood;
  const history = (emotion?.events ?? []).filter(({ delivered_at }) => delivered_at).slice(0, 14).reverse();
  const costValue = cost.estimated_cny == null ? `${count.format(cost.input_tokens + cost.output_tokens)} 个词元` : yuan.format(cost.estimated_cny);
  const costNote = cost.estimated_cny != null ? '近七日估算金额，按配置的模型费率和已记录用量计算。' :
    !cost.usage_calls ? '近七日尚未收到模型用量回报。' : !cost.rates_configured ?
      '尚未配置费率，图表展示模型回报的实际用量。' :
      '部分调用缺少用量或费率，图表展示已采集的实际用量。';
  return <Box sx={{ display: 'grid', gap: { xs: 1.5, md: 2 }, gridTemplateColumns: { xs: 'minmax(0, 1fr)', sm: 'repeat(2, minmax(0, 1fr))', lg: 'repeat(3, minmax(0, 1fr))' } }}>
    <MonitorCard title="今日学习与对话"
      value={`${count.format(today?.units ?? 0)} 个单元 · ${localTurns == null ? '—' : count.format(localTurns)} 个回合`}
      note={localTurns == null ? '暂时无法读取浏览器会话库。图表展示服务端已有的诊断记录。' : '今日回合来自浏览器会话库。图表回合来自近七日服务诊断。'}
      option={axisChart(theme, days, [histogram('新建单元', data.series.map(({ units }) => units)), histogram('已记录回合', data.series.map(({ turns }) => turns))], { whole: true })} />
    <MonitorCard title="响应延迟"
      value={latency ? `95% 分位 ${count.format(latency.p95_ms)} 毫秒` : '暂无延迟样本'}
      note={latency ? `最近有样本的日期 ${latency.day.slice(5)}，仅统计有成功结果的回合。` : '资料问答和学习成功后将记录响应耗时。'}
      empty="近七日没有成功回合的耗时记录"
      option={latency && axisChart(theme, days, [trend('中位耗时（毫秒）', data.series.map(({ p50_ms }) => p50_ms)), trend('95% 分位（毫秒）', data.series.map(({ p95_ms }) => p95_ms))])} />
    <MonitorCard title="模型成本" value={costValue} note={costNote}
      empty="等待模型返回用量数据" option={cost.usage_calls > 0 ? axisChart(theme, days, [
        histogram('输入词元', data.series.map((row) => row.usage_calls ? row.input_tokens : null), 'usage'),
        histogram('输出词元', data.series.map((row) => row.usage_calls ? row.output_tokens : null), 'usage'),
      ], { whole: true }) : null} />
    <MonitorCard title="知识库健康" value={`${count.format(ready)} 份可检索`}
      note={data.worker_available ? '资料处理服务近期有心跳。' : '暂未收到资料处理服务心跳。'} empty="知识库中还没有资料"
      action={<SourceButton size="small" to={listPath('documents')}>查看资料</SourceButton>}
      option={data.knowledge.length ? donut(theme, data.knowledge, { running: '索引处理中' }) : null} />
    <MonitorCard title="心情趋势"
      value={emotion ? `舒服度 ${emotion.comfort.toFixed(1)} · 精力 ${emotion.energy.toFixed(1)}` : '心情暂不可读'}
      note="使用最近 14 条带时间的心情事件。" empty="新的情绪事件产生后会显示趋势"
      action={<SourceButton size="small" to={recordPath('mood', 'current')}>查看心情</SourceButton>}
      option={history.length ? axisChart(theme, history.map(({ delivered_at }) => shortTime.format(new Date(delivered_at))), [
        trend('舒服度', history.map(({ comfort }) => comfort)), trend('精力', history.map(({ energy }) => energy)),
      ], { min: -1, max: 1 }) : null} />
    <MonitorCard title="后台任务" value={`${count.format(outstanding)} 项待完成`}
      note="显示进行中任务和近七日有更新的任务。" empty="当前没有近期后台任务"
      action={<SourceButton size="small" to={listPath('jobs')}>任务中心</SourceButton>}
      option={data.tasks.length ? donut(theme, data.tasks, { running: '执行中' }) : null} />
  </Box>;
}

export function AdminDashboard() {
  const visible = usePageVisibility();
  const query = useGetOne('monitoring', { id: 'dashboard' }, {
    enabled: visible, retry: false, refetchInterval: visible ? 10000 : false,
    refetchIntervalInBackground: false, refetchOnWindowFocus: false,
  });
  const { data, dataUpdatedAt, isPending, error, refetch } = query;
  const localTurns = useLocalTurnCount(data?.checked_at, visible);
  return <Stack spacing={1.5} sx={{ pb: 3 }}>
    <Title title="工作概览" />
    {isPending && visible && <LinearProgress aria-label="正在读取监控数据" />}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} lastUpdated={dataUpdatedAt} />}
    {data && <>
      <DashboardOverview data={data} localTurns={localTurns} visible={visible} />
      <Accordion disableGutters elevation={0} sx={{ border: '1px solid', borderColor: 'divider', borderRadius: '10px !important', '&:before': { display: 'none' } }}>
        <AccordionSummary expandIcon={<ExpandMoreOutlined />}><Typography fontWeight={700}>趋势与详细指标</Typography></AccordionSummary>
        <AccordionDetails><DashboardGrid data={data} localTurns={localTurns} /></AccordionDetails>
      </Accordion>
      <Typography variant="caption" color="text.secondary">更新于 {fullTime.format(new Date(data.checked_at))} · {visible ? '每 10 秒刷新' : '已暂停刷新'}</Typography>
    </>}
  </Stack>;
}

function DashboardOverview({ data, localTurns, visible }) {
  const documents = useGetList('documents', { pagination: { page: 1, perPage: 8 }, sort: { field: 'updated_at', order: 'DESC' } }, { retry: false, enabled: visible, refetchInterval: visible ? 10000 : false });
  const ready = data.knowledge.find(({ status }) => status === 'ready')?.count ?? 0;
  const tasks = data.tasks.filter(({ status }) => ['queued', 'running'].includes(status));
  const outstanding = tasks.reduce((sum, item) => sum + item.count, 0);
  const today = data.series.at(-1);
  const latency = [...data.series].reverse().find((item) => item.p95_ms != null);
  const metrics = [
    ['已就绪的资料', `${count.format(ready)} 份`],
    ['今日学习与对话', `${count.format(today?.units ?? 0)} 个单元 / ${localTurns == null ? '—' : count.format(localTurns)} 个回合`],
    ['后台待完成任务', `${count.format(outstanding)} 项`],
    ['响应耗时（95% 分位）', latency ? `${count.format(latency.p95_ms)} 毫秒` : '暂无样本'],
  ];
  return <>
    <Card><Box sx={{ display: 'grid', gridTemplateColumns: { xs: '1fr 1fr', md: 'repeat(4, 1fr)' }, py: 1.25 }}>
      {metrics.map(([label, value], index) => <Box key={label} sx={{ px: 2.5, minHeight: 50, borderLeft: index ? '1px solid' : 'none', borderColor: 'divider' }}>
        <Typography fontSize={12} color="text.secondary">{label}</Typography>
        <Typography fontSize={20} fontWeight={700} mt={0.5}>{value}</Typography>
      </Box>)}
    </Box></Card>
    <Box sx={{ display: 'grid', gridTemplateColumns: { xs: 'minmax(0, 1fr)', lg: 'minmax(0, 1fr) 280px' }, gap: 1.75, alignItems: 'start' }}>
      <Card sx={{ minWidth: 0 }}>
        <Stack direction="row" justifyContent="space-between" alignItems="center" px={2} py={0.75} sx={{ borderBottom: '1px solid', borderColor: 'divider' }}>
          <Typography fontWeight={700}>资料状态 <Typography component="span" variant="caption" color="text.secondary" ml={1}>{documents.total ?? '—'} 份资料</Typography></Typography>
          <SourceButton size="small" to={listPath('documents')}>管理全部资料 →</SourceButton>
        </Stack>
        {documents.isPending && <LinearProgress aria-label="正在加载资料" />}
        {documents.error && <ReadProblem error={documents.error} onRetry={documents.refetch} />}
        {documents.data?.length === 0 && <Typography color="text.secondary" p={3}>尚未导入资料，导入后可在此查看处理状态。</Typography>}
        {Boolean(documents.data?.length) && <Box sx={{ overflowX: 'auto' }}><Table size="small" aria-label="最近更新的资料">
          <TableHead><TableRow>{['资料名称', '格式', '状态', '最近更新'].map((label) => <TableCell key={label}>{label}</TableCell>)}</TableRow></TableHead>
          <TableBody>{documents.data.map((document) => <TableRow key={document.id} hover>
            <TableCell sx={{ minWidth: 220 }}><SourceButton to={recordPath('documents', document.id)} sx={{ px: 0, justifyContent: 'flex-start', color: 'text.primary', textAlign: 'left' }}>{document.display_name}</SourceButton><Typography variant="caption" display="block" color="text.secondary">{document.tags?.join(' · ') || '无标签'}</Typography></TableCell>
            <TableCell>{({ markdown: 'Markdown', html: 'HTML', docx: 'Word', pdf: 'PDF' })[document.format] ?? document.format}</TableCell>
            <TableCell><StateBadge value={document.status} /></TableCell>
            <TableCell sx={{ whiteSpace: 'nowrap' }}>{document.updated_at ? shortTime.format(new Date(document.updated_at)) : '—'}</TableCell>
          </TableRow>)}</TableBody>
        </Table></Box>}
      </Card>
      <Stack spacing={1.5}>
        <Panel title="后台任务" compact><Typography fontWeight={600}>{outstanding ? `${outstanding} 项待完成任务` : '暂无待完成任务'}</Typography>
          {tasks.map((item) => <Typography key={item.status} variant="body2" color="text.secondary">{labels[item.status]}：{item.count} 项</Typography>)}
          <SourceButton size="small" to={listPath('jobs')}>查看任务 →</SourceButton>
        </Panel>
        <Panel title="运行概况" compact>
          <Typography variant="body2" color="text.secondary">资料处理服务：{data.worker_available ? '近期有心跳' : '暂未收到心跳'}</Typography>
          <Typography variant="body2" color="text.secondary">模型用量：{data.cost.usage_calls ? `${count.format(data.cost.input_tokens + data.cost.output_tokens)} 个词元` : '尚未回报'}</Typography>
          <SourceButton size="small" to="/admin/runtime-health/current/show">查看项目健康 →</SourceButton>
        </Panel>
        <Panel title="小七的心情" compact><Typography variant="body2" color="text.secondary">{data.mood ? `舒服度 ${data.mood.comfort.toFixed(1)} · 精力 ${data.mood.energy.toFixed(1)}` : '暂不可读'}</Typography><SourceButton size="small" to={recordPath('mood', 'current')}>查看 →</SourceButton></Panel>
      </Stack>
    </Box>
  </>;
}

function HealthChecks({ items }) {
  return <Stack spacing={1.5}>
    {items.map(({ id, label, status, detail, elapsed_ms }) => <Stack key={id} spacing={0.5}>
      <Stack direction="row" alignItems="center" gap={1} flexWrap="wrap">
        <Typography fontWeight={600}>{label.replace('资料处理 Worker', '资料处理服务')}</Typography><StateBadge value={status} />
        {elapsed_ms != null && <Typography variant="caption" color="text.secondary">{elapsed_ms} 毫秒</Typography>}
      </Stack>
      <Typography variant="body2" color="text.secondary">{detail.replace('Worker 心跳', '资料处理服务心跳')}</Typography>
    </Stack>)}
  </Stack>;
}

function RecentErrors({ events }) {
  if (!events) return <Alert severity="warning">暂时无法读取错误记录。</Alert>;
  if (!events.length) return <Alert severity="info">近七日暂无错误记录。</Alert>;
  return <Stack spacing={1.5}>
    {events.map(({ id, at, status, code, resource }) => <Stack key={`${resource}:${id}`}
      direction={{ xs: 'column', md: 'row' }} justifyContent="space-between" alignItems={{ md: 'center' }} gap={0.5}>
      <Stack direction="row" spacing={1} alignItems="center" flexWrap="wrap">
        <Typography>{resource === 'job' ? '后台任务' : '对话回合'}</Typography><StateBadge value={status} />
        {code && <Typography variant="body2" title={code} color="text.secondary">{errorLabels[code] ?? '运行错误'}</Typography>}
        <Typography variant="body2" color="text.secondary">{fullTime.format(new Date(at))}</Typography>
      </Stack>
      <SourceButton size="small" to={recordPath(resource === 'job' ? 'jobs' : 'runtime-turns', id)}>查看详情</SourceButton>
    </Stack>)}
  </Stack>;
}

export function ProjectHealth() {
  const provider = useDataProvider();
  const query = useGetOne('monitoring', { id: 'health' }, { retry: false });
  const [probe, setProbe] = useState(null);
  const [probeError, setProbeError] = useState(null);
  const [running, setRunning] = useState(false);
  const { data, error, isPending, dataUpdatedAt, refetch } = query;

  async function runProbe() {
    setRunning(true);
    setProbeError(null);
    try {
      setProbe(await provider.request('/monitoring/health/probe', { method: 'POST' }));
      await refetch();
    } catch (failure) {
      setProbeError(failure);
    } finally {
      setRunning(false);
    }
  }

  return <Stack spacing={2} sx={{ mt: 2 }}>
    <Title title="项目健康" />
    <Stack direction="row" justifyContent="space-between" alignItems="center" flexWrap="wrap" gap={1}>
      <Stack direction="row" spacing={1} alignItems="center">
        <Typography variant="h5" component="h1" fontWeight={750}>项目健康</Typography>
        {data && <StateBadge value={data.overall} />}
      </Stack>
      <Button variant="contained" onClick={runProbe} disabled={running}>{running ? '正在执行深度探针' : '运行深度探针'}</Button>
    </Stack>
    {isPending && <LinearProgress aria-label="正在读取健康状态" />}
    {error && <ReadProblem error={error} onRetry={refetch} hasData={Boolean(data)} lastUpdated={dataUpdatedAt} />}
    {running && <LinearProgress aria-label="深度探针正在执行" />}
    {probeError && <Alert severity="error">深度探针执行失败。{probeError.message}</Alert>}
    {probe && <Panel title={`探针结果 · ${fullTime.format(new Date(probe.checked_at))}`}><HealthChecks items={probe.checks} /></Panel>}
    {data && <Box sx={{ display: 'grid', gap: 2, alignItems: 'start', gridTemplateColumns: { xs: 'minmax(0, 1fr)', lg: 'minmax(0, 1fr) minmax(0, 1.35fr)' } }}>
      <Panel title="服务状态">
        <Typography variant="body2" color="text.secondary">检查于 {fullTime.format(new Date(data.checked_at))}</Typography>
        <HealthChecks items={data.services} />
      </Panel>
      <Panel title="近七日错误"><RecentErrors events={data.errors} /></Panel>
    </Box>}
  </Stack>;
}
