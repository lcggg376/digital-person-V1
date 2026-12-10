import { createRoot } from 'react-dom/client';
import { Admin, AppBar, CustomRoutes, HttpError, Layout, Menu, Resource, Title, TitlePortal, defaultTheme, useRefresh, useSidebarState } from 'react-admin';
import { createBrowserRouter, Route, RouterProvider } from 'react-router-dom';
import { Alert, Box, Button, Stack, Typography } from '@mui/material';
import RefreshOutlined from '@mui/icons-material/RefreshOutlined';
import FileUploadOutlined from '@mui/icons-material/FileUploadOutlined';
import DashboardOutlined from '@mui/icons-material/DashboardOutlined';
import ForumOutlined from '@mui/icons-material/ForumOutlined';
import TrendingUpOutlined from '@mui/icons-material/TrendingUpOutlined';
import QuizOutlined from '@mui/icons-material/QuizOutlined';
import EventNoteOutlined from '@mui/icons-material/EventNoteOutlined';
import MenuBookOutlined from '@mui/icons-material/MenuBookOutlined';
import SearchOutlined from '@mui/icons-material/SearchOutlined';
import LanguageOutlined from '@mui/icons-material/LanguageOutlined';
import FaceOutlined from '@mui/icons-material/FaceOutlined';
import PsychologyOutlined from '@mui/icons-material/PsychologyOutlined';
import MoodOutlined from '@mui/icons-material/MoodOutlined';
import AssessmentOutlined from '@mui/icons-material/AssessmentOutlined';
import MonitorHeartOutlined from '@mui/icons-material/MonitorHeartOutlined';
import FactCheckOutlined from '@mui/icons-material/FactCheckOutlined';
import TaskAltOutlined from '@mui/icons-material/TaskAltOutlined';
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
import { ingestionPath } from './jobs.jsx';

const provider = createAdminDataProvider({ conversations: browserConversations(), ErrorType: HttpError });

const groups = [
  ['会话与学习', [['会话记录', 'conversation-turns', ForumOutlined], ['学习进度', 'learning-progress', TrendingUpOutlined], ['题目与答案', 'questions', QuizOutlined], ['学习计划', 'learning-plans', EventNoteOutlined]]],
  ['资料与知识', [['资料管理', 'documents', MenuBookOutlined], ['检索调试', 'search-debug', SearchOutlined], ['外部资料', 'external-materials', LanguageOutlined]]],
  ['人格与记忆', [['人格', 'personality/current', FaceOutlined], ['长期记忆', 'memories', PsychologyOutlined], ['心情', 'mood/current/show', MoodOutlined]]],
  ['运行与维护', [['评测体系', 'evaluation-reports', AssessmentOutlined], ['项目健康', 'runtime-health/current/show', MonitorHeartOutlined], ['审计日志', 'audit-events', FactCheckOutlined], ['任务中心', 'jobs', TaskAltOutlined]]],
];

const theme = {
  ...defaultTheme,
  palette: {
    ...defaultTheme.palette,
    primary: { main: '#2958b8' },
    success: { main: '#166354' },
    background: { default: '#edf4fc', paper: '#fcfdff' },
    text: { primary: '#172d4d', secondary: '#536984' },
    divider: '#d7e3f2',
  },
  shape: { borderRadius: 10 },
  sidebar: { width: 204, closedWidth: 60 },
  typography: { ...defaultTheme.typography, fontSize: 13, fontFamily: '"Microsoft YaHei UI", "Microsoft YaHei", "PingFang SC", sans-serif' },
  components: {
    ...defaultTheme.components,
    MuiAppBar: { styleOverrides: { root: { backgroundColor: '#fcfdff', color: '#172d4d', boxShadow: '0 1px 0 #d7e3f2' } } },
    MuiPaper: { styleOverrides: { rounded: { borderRadius: 10 } } },
    MuiCard: { styleOverrides: { root: {
      border: '1px solid #d7e3f2', boxShadow: '0 6px 22px rgba(36, 72, 120, 0.04)',
      backgroundImage: 'none',
    } } },
    MuiCardContent: { styleOverrides: { root: {
      padding: 20, '&:last-child': { paddingBottom: 20 },
      '@media (max-width: 599px)': { padding: 16, '&:last-child': { paddingBottom: 16 } },
    } } },
    MuiButton: { styleOverrides: { root: {
      textTransform: 'none', fontWeight: 600, borderRadius: 8, minHeight: 36,
    }, contained: { boxShadow: 'none', '&:hover': { boxShadow: 'none' } } } },
    MuiOutlinedInput: { styleOverrides: { root: {
      backgroundColor: '#fcfdff', borderRadius: 8,
      '& .MuiOutlinedInput-notchedOutline': { borderColor: '#c7d7eb' },
    } } },
    MuiTableCell: { styleOverrides: { root: {
      borderBottom: '1px solid #e7eef7', padding: '12px 16px',
    }, head: {
      backgroundColor: '#f3f7fd', color: '#536984', fontSize: '0.8125rem', fontWeight: 700,
      whiteSpace: 'nowrap',
    } } },
    MuiTableRow: { styleOverrides: { root: {
      '&.MuiTableRow-hover:hover': { backgroundColor: '#f2f7fe' },
      '&:last-child .MuiTableCell-body': { borderBottom: 0 },
    } } },
    MuiTablePagination: { styleOverrides: { root: { color: '#536984' } } },
    MuiChip: { styleOverrides: { root: { fontWeight: 600 } } },
    RaLayout: { styleOverrides: { root: {
      '& .RaLayout-content': { padding: '14px 18px 24px', minWidth: 0 },
      '& .RaLayout-appFrame': { marginTop: '54px' },
      '@media (max-width: 899px)': { '& .RaLayout-content': { padding: '12px 12px 24px' } },
    } } },
    RaSidebar: { styleOverrides: { root: {
      '& .RaSidebar-fixed': { backgroundColor: '#192e4c', borderRight: 0, height: 'calc(100vh - 54px)', overflowY: 'auto' },
      '& .MuiPaper-root': { backgroundColor: '#192e4c', color: '#e5eefb' },
    } } },
    RaMenu: { styleOverrides: { root: {
      padding: '10px 10px 24px', boxSizing: 'border-box', width: '100%', marginTop: 0,
      '&.RaMenu-closed .admin-menu-group-label': { visibility: 'hidden', height: 12, padding: 0 },
    } } },
    RaMenuItemLink: { styleOverrides: { root: {
      minHeight: 36, borderRadius: 7, marginBottom: 2, padding: '7px 10px', fontSize: '0.8125rem',
      color: '#e0eaf8',
      '& .RaMenuItemLink-icon': { minWidth: 30, color: '#a2b6d1' },
      '& .RaMenuItemLink-icon svg': { fontSize: 17 },
      '&:hover': { backgroundColor: '#263f60', color: '#fff' },
      '&.RaMenuItemLink-active': { backgroundColor: '#2958b8', color: '#fff', fontWeight: 700 },
      '&.RaMenuItemLink-active .RaMenuItemLink-icon': { color: '#fff' },
    } } },
  },
};

function AdminMenu() {
  return <Menu>
    <Menu.Item to="/admin/" primaryText="仪表盘" leftIcon={<DashboardOutlined />} />
    {groups.map(([label, entries]) => <Stack key={label}>
      <Typography className="admin-menu-group-label" sx={{ px: 1.25, pt: 2, pb: 0.75, fontSize: '0.68rem', fontWeight: 700, letterSpacing: '0.06em', color: '#91a3ba', whiteSpace: 'nowrap' }}>{label}</Typography>
      {entries.map(([name, path, Icon]) => <Menu.Item key={path} to={`/admin/${path}`} primaryText={name} leftIcon={<Icon />} />)}
    </Stack>)}
  </Menu>;
}

function AdminAppBar(props) {
  const refresh = useRefresh();
  const [open] = useSidebarState();
  return <AppBar {...props} userMenu={false} toolbar={false} sx={{ '& .MuiToolbar-root': { minHeight: '54px !important', px: 2, gap: 1 }, '& .RaAppBar-menuButton': { order: 1, mr: 0 } }}>
    <Box sx={{ display: { xs: 'none', md: 'flex' }, order: 0, alignSelf: 'stretch', alignItems: 'center', gap: 1.25, width: open ? 204 : 60, ml: -2, pl: open ? 2.5 : 1, flexShrink: 0, bgcolor: '#192e4c', color: '#fff', transition: 'width .2s' }}>
      <Typography fontSize={23} fontWeight={800}>小七</Typography>{open && <Typography fontSize={11} color="#afc2dc">管理后台</Typography>}
    </Box>
    <Box sx={{ order: 2, minWidth: 0, flex: 1, overflow: 'hidden', '& h6': { fontSize: 16, fontWeight: 700, whiteSpace: 'nowrap', overflow: 'hidden', textOverflow: 'ellipsis' } }}><TitlePortal /></Box>
    <Stack direction="row" spacing={1} sx={{ order: 3, flexShrink: 0 }}>
      <Button component="a" href="/" sx={{ display: { xs: 'none', sm: 'inline-flex' } }}>返回演播台 ↗</Button>
      <Button variant="outlined" startIcon={<RefreshOutlined />} onClick={refresh}>刷新</Button>
      <SourceButton variant="contained" startIcon={<FileUploadOutlined />} to={ingestionPath}>导入资料</SourceButton>
    </Stack>
  </AppBar>;
}

function AdminLayout(props) { return <Layout {...props} appBarAlwaysOn appBar={AdminAppBar} menu={AdminMenu} />; }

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
