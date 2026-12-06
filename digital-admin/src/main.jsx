import { createRoot } from 'react-dom/client';
import { Admin, CustomRoutes, HttpError, Layout, Menu, Resource } from 'react-admin';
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
import {
  CleanupShow, CleanupsList, ConversationShow, ConversationsList, Dashboard, HealthShow,
  LearningRecordsList, LearningRecordShow, MoodShow, ProgressList, ProgressShow,
  ReportsList, ReportShow, simpleResources, simpleRoutes,
} from './readOnly.jsx';
import { SourceButton } from './workspace.jsx';

const provider = createAdminDataProvider({ conversations: browserConversations(), ErrorType: HttpError });

const groups = [
  ['资料与知识', [['资料库', 'documents'], ['资料主题', 'learning-topics'], ['知识整理任务', 'organization-jobs'], ['知识整理建议', 'organization-suggestions'], ['删除清理', 'deletion-cleanups']]],
  ['任务与评测', [['任务中心', 'jobs'], ['评测报告', 'evaluation-reports']]],
  ['会话与学习', [['会话记录', 'conversations'], ['学习进度', 'learning-progress'], ['学习记录', 'learning-records']]],
  ['人格与记忆', [['人格设定', 'personality/current'], ['角色资源', 'companion-assets'], ['长期记忆', 'memories'], ['记忆提炼', 'memory-jobs'], ['小七心情', 'mood/current/show']]],
  ['运行与维护', [['运行体检', 'runtime-health/current/show'], ['回合诊断', 'runtime-turns'], ['备份状态', 'backups'], ['审计日志', 'audit-events']]],
];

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
  return <Admin basename="/admin" title="小七管理后台" layout={AdminLayout} dashboard={Dashboard}
    dataProvider={provider} i18nProvider={i18nProvider} catchAll={NotFound} disableTelemetry>
    <Resource name="documents" options={{ label: '资料库' }} list={DocumentsList} show={DocumentShow} edit={DocumentEdit} />
    <Resource name="jobs" options={{ label: '任务中心' }} list={JobsList} show={JobShow} create={JobCreate} />
    <Resource name="learning-topics" options={{ label: '资料主题' }} list={TopicsList} show={TopicShow} create={TopicCreate} edit={TopicEdit} />
    <Resource name="organization-jobs" options={{ label: '知识整理任务' }} list={OrganizationList} show={OrganizationShow} create={OrganizationCreate} />
    <Resource name="organization-suggestions" options={{ label: '知识整理建议' }} list={SuggestionsList} show={SuggestionShow} />
    <Resource name="deletion-cleanups" options={{ label: '删除清理' }} list={CleanupsList} show={CleanupShow} />
    <Resource name="evaluation-reports" options={{ label: '评测报告' }} list={ReportsList} show={ReportShow} />
    <Resource name="conversations" options={{ label: '会话记录' }} list={ConversationsList} show={ConversationShow} />
    <Resource name="learning-progress" options={{ label: '学习进度' }} list={ProgressList} show={ProgressShow} />
    <Resource name="learning-records" options={{ label: '学习记录' }} list={LearningRecordsList} show={LearningRecordShow} />
    <Resource name="runtime-health" options={{ label: '运行体检' }} show={HealthShow} />
    <Resource name="mood" options={{ label: '小七心情' }} show={MoodShow} />
    {Object.entries(simpleResources).map(([name, definition]) => (
      <Resource key={name} name={name} options={{ label: definition.title }} {...simpleRoutes(name, definition)} />
    ))}
    <CustomRoutes><Route path="personality/current" element={<PersonalityShow />} /></CustomRoutes>
  </Admin>;
}

const router = createBrowserRouter([{ path: '/admin/*', element: <Workspace /> }]);
createRoot(document.getElementById('root')).render(<RouterProvider router={router} />);
