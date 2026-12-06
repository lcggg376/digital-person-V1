import { createRoot } from 'react-dom/client';
import { Admin, CustomRoutes, HttpError, Layout, Menu, Resource, Title, defaultTheme } from 'react-admin';
import { createBrowserRouter, Route, RouterProvider } from 'react-router-dom';
import { Alert, Stack, Typography } from '@mui/material';
import { browserConversations } from './conversations.js';
import { createAdminDataProvider } from './dataProvider.js';
import { DocumentEdit, DocumentsList, DocumentShow } from './documents.jsx';
import { JobCreate, JobsList, JobShow } from './jobs.jsx';
import {
  OrganizationCreate, OrganizationList, OrganizationShow, SuggestionsList,
  SuggestionShow, TopicCreate, TopicEdit, TopicsList, TopicShow,
} from './knowledge.jsx';
import { PersonalityShow } from './personality.jsx';
import { AdminDashboard, ProjectHealth } from './monitoring.jsx';
import { LearningPlans, ProgressDetail, QuestionsList, QuestionShow } from './learningAdmin.jsx';
import { SearchDebug } from './searchDebug.jsx';
import {
  CleanupShow, CleanupsList, ConversationShow, ConversationsList, ConversationTurnsList, ConversationTurnShow,
  LearningRecordsList, LearningRecordShow, MoodShow, ProgressList,
  ReportsList, ReportShow, simpleResources, simpleRoutes,
} from './readOnly.jsx';
import { SourceButton } from './workspace.jsx';

const provider = createAdminDataProvider({ conversations: browserConversations(), ErrorType: HttpError });

const groups = [
  ['会话与学习', [['会话记录', 'conversation-turns'], ['学习进度', 'learning-progress'], ['题目与答案', 'questions'], ['学习计划', 'learning-plans']]],
  ['资料与知识', [['知识库', 'documents'], ['检索调试', 'search-debug'], ['外部资料', 'external-materials']]],
  ['人格与记忆', [['人格', 'personality/current'], ['长期记忆', 'memories'], ['心情', 'mood/current/show']]],
  ['运行与维护', [['评测体系', 'evaluation-reports'], ['项目健康', 'runtime-health/current/show'], ['审计日志', 'audit-events'], ['任务中心', 'jobs']]],
];

const theme = {
  ...defaultTheme,
  palette: { ...defaultTheme.palette, primary: { main: '#315ea8' }, background: { default: '#eef3fa', paper: '#fcfdff' } },
  shape: { borderRadius: 10 },
};

function AdminMenu() {
  return <Menu>
    <Menu.Item to="/admin/" primaryText="仪表盘" />
    {groups.map(([label, entries]) => <Stack key={label} spacing={0.25}>
      <Typography sx={{ px: 2, pt: 1 }} variant="overline" color="text.secondary">{label}</Typography>
      {entries.map(([name, path]) => <Menu.Item key={path} to={`/admin/${path}`} primaryText={name} />)}
    </Stack>)}
  </Menu>;
}

function AdminLayout(props) { return <Layout {...props} menu={AdminMenu} />; }

function NotFound() {
  return <Alert severity="warning">后台页面不存在。<SourceButton to="/admin/">返回仪表盘</SourceButton></Alert>;
}

function ExternalMaterials() {
  return <Stack spacing={2}><Title title="外部资料" />
    <Alert severity="info">未实现。外部资料接入后将在此查看。</Alert>
  </Stack>;
}

const translations = {
  'ra.action.save': '保存', 'ra.action.create': '新建', 'ra.action.cancel': '取消',
  'ra.action.clear_input_value': '清空', 'ra.action.delete': '删除', 'ra.action.edit': '编辑',
  'ra.action.refresh': '刷新', 'ra.action.show': '查看', 'ra.action.undo': '撤销',
  'ra.action.remove': '移除', 'ra.action.add_filter': '添加筛选', 'ra.action.remove_filter': '移除筛选',
  'ra.action.list': '返回列表', 'ra.message.invalid_form': '请检查表单输入',
  'ra.message.unsaved_changes': '你还有未保存的修改，确认离开？',
  'ra.message.loading': '正在加载', 'ra.message.error': '读取发生错误', 'ra.message.not_found': '找不到记录',
  'ra.input.file.upload_single': '拖放文件或点击选择', 'ra.input.file.upload_several': '拖放文件或点击选择',
  'ra.navigation.page_rows_per_page': '每页条数', 'ra.navigation.page_next': '下一页',
  'ra.navigation.page_previous': '上一页', 'ra.navigation.page_range_info': '%{offsetBegin}–%{offsetEnd} 共 %{total}',
  'ra.navigation.no_results': '无结果', 'ra.notification.http_error': '请求失败',
  'ra.validation.required': '此项必填',
};

const i18nProvider = {
  getLocale: () => 'zh-CN', changeLocale: () => Promise.resolve(),
  getLocales: () => [{ locale: 'zh-CN', name: '简体中文' }],
  translate(key, options = {}) {
    const text = translations[key] ?? options._ ?? key;
    return String(text).replace(/%\{(\w+)\}/g, (matched, variable) => options[variable] ?? matched);
  },
};

function Workspace() {
  return <Admin basename="/admin" title="小七管理后台" layout={AdminLayout} dashboard={AdminDashboard} theme={theme}
    dataProvider={provider} i18nProvider={i18nProvider} catchAll={NotFound} disableTelemetry>
    <Resource name="documents" options={{ label: '知识库' }} list={DocumentsList} show={DocumentShow} edit={DocumentEdit} />
    <Resource name="jobs" options={{ label: '任务中心' }} list={JobsList} show={JobShow} create={JobCreate} />
    <Resource name="learning-topics" options={{ label: '资料主题' }} list={TopicsList} show={TopicShow} create={TopicCreate} edit={TopicEdit} />
    <Resource name="organization-jobs" options={{ label: '知识整理任务' }} list={OrganizationList} show={OrganizationShow} create={OrganizationCreate} />
    <Resource name="organization-suggestions" options={{ label: '知识整理建议' }} list={SuggestionsList} show={SuggestionShow} />
    <Resource name="deletion-cleanups" options={{ label: '删除清理' }} list={CleanupsList} show={CleanupShow} />
    <Resource name="evaluation-reports" options={{ label: '评测报告' }} list={ReportsList} show={ReportShow} />
    <Resource name="conversations" options={{ label: '会话记录' }} list={ConversationsList} show={ConversationShow} />
    <Resource name="conversation-turns" options={{ label: '会话记录' }} list={ConversationTurnsList} show={ConversationTurnShow} />
    <Resource name="learning-progress" options={{ label: '学习进度' }} list={ProgressList} show={ProgressDetail} />
    <Resource name="questions" options={{ label: '题目与答案' }} list={QuestionsList} show={QuestionShow} />
    <Resource name="learning-records" options={{ label: '学习记录' }} list={LearningRecordsList} show={LearningRecordShow} />
    <Resource name="runtime-health" options={{ label: '项目健康' }} show={ProjectHealth} />
    <Resource name="mood" options={{ label: '心情' }} show={MoodShow} />
    {Object.entries(simpleResources).map(([name, definition]) => (
      <Resource key={name} name={name} options={{ label: definition.title }} {...simpleRoutes(name, definition)} />
    ))}
    <CustomRoutes>
      <Route path="personality/current" element={<PersonalityShow />} />
      <Route path="learning-plans" element={<LearningPlans />} />
      <Route path="search-debug" element={<SearchDebug />} />
      <Route path="external-materials" element={<ExternalMaterials />} />
    </CustomRoutes>
  </Admin>;
}

const router = createBrowserRouter([{ path: '/admin/*', element: <Workspace /> }]);
createRoot(document.getElementById('root')).render(<RouterProvider router={router} />);
