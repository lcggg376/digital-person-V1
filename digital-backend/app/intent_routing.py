"""Shared intent decisions. Business writes remain in the existing UI and APIs."""

import asyncio
import logging
import re
import unicodedata
from collections.abc import Awaitable, Callable
from time import monotonic
from uuid import UUID

from pydantic import BaseModel, Field

logger = logging.getLogger(__name__)
RULE_VERSION = "2"
INTENT_TIMEOUT = 1.0
Model = Callable[[str, dict], Awaitable[dict]]

# Ordered from concrete operations to ordinary replies. Quoted text is masked first.
PATTERNS = {
    "teach.return_to_chat": r"退出(?:学习|教学)|结束(?:学习|教学)|"
                           r"(?:回到|返回)(?:普通|自由)?(?:对话|问答)|"
                           r"(?:暂停|先不)(?:继续)?学(?:习)?|先聊(?:一)?会|先聊(?:聊天|聊)|"
                           r"^(?:先)?不(?:继续)?学(?:习)?了$",
    "teach.progress": r"(?:学到|做到|复习到)(?:哪[里儿]?|第几)|(?:还剩|还有)几题|上回评阅结果",
    "teach.recommend": r"今天学什么|推荐我.{0,8}(?:学|复习)|我该先复习什么|先复习哪",
    "teach.resume": r"继续(?:上次|上回|之前|这份|刚才的)?(?:的)?学(?:习)?|继续上次|"
                    r"接着(?:上次|上回|刚才|上节|原来的)(?:学习?)?|接着学习?|"
                    r"恢复学习|从上次停的地方",
    "teach.start": r"带我(?:系统)?(?:学习|学)(?:一下)?|开始(?:正式)?学习|"
                   r"系统学(?:习)?(?:一下)?|从头(?:一节一节)?学|一步步(?:带我)?学|"
                   r"按(?:学习)?计划带我(?:学|过)|从第.{1,5}章开始学",
    "teach.assess": r"开始(?:正式)?考核|进入(?:考核|测试)|考考我|出题测我|"
                    r"现在测试我|看看我掌握了没有",
    "teach.answer": r"^(?:这题)?我选\s*[A-Da-d一二三四]|^(?:我(?:的)?答案(?:是|为)|把答案改成)|"
                    r"^(?:确认作答|提交(?:这题|答案|本题))",
    "teach.review": r"看(?:看)?这轮反馈|看(?:看)?我错在哪|错题(?:复习|复盘)|复习.{0,6}错题|"
                    r"复盘(?:这一轮|这轮|本轮|刚才)|回顾(?:本轮|这轮)",
    "task.status": r"任务.{0,6}(?:进展|进度|怎么样|结果)|(?:评测|重建|整理|导入|入库|索引).{0,16}"
                   r"(?:完成了吗|好了吗|还在跑吗|做完了吗|进度|结果|状态)|任务号|"
                   r"(?:查|看).{0,10}(?:评测结果|导入任务|任务状态)",
    "task.prepare": r"(?P<rebuild>重建.{0,24}索引|(?:重新建|重做|重新生成).{0,12}索引|"
                    r"^重建(?:这个|那个|这份|那份|它)(?:吧|一下)?$)|"
                    r"(?P<organization>(?:发起|启动|开始).{0,14}整理|"
                    r"整理.{0,22}(?:章节|资料).{0,8}知识点)|"
                    r"(?P<evaluation>(?:发起|启动|开始).{0,14}评测|"
                    r"(?:跑|做)(?:一(?:次|轮)|个)?整体评测)|"
                    r"(?P<retry>重试.{0,20}(?:任务|失败|入库))|"
                    r"(?P<ingestion>(?:导入|上传)(?:一下)?(?:这|那|我的|本地|一份|文件|资料|$))",
    "task.deliver": r"整理成|写(?:一份|一个|个)|(?:帮我|做|给我|列|生成|输出|起草|写|总结成|改写成)"
                    r".{0,24}(?:提纲|表格|清单|文案|模板|汇报|对照表|条|练习题|方案)|"
                    r"整理.{0,24}(?:清单|提纲|表格)|(?:给|出).{0,8}(?:两道|几道|[一二三四五六七八九十]道)练习题",
    "chat.source": r"(?:出处|依据)(?:在哪|(?:是)?什么|呢)|给.{0,5}(?:出处|原文|页码)|"
                   r"(?:哪一?|第几)(?:页|段)|引用哪一句|看原文|定位.{0,8}段落|原文出处|标.{0,6}原文",
    "chat.ask_material": r"(?:按|照|根据|结合|基于|依据|依照|对照|查一下|看看|参考|参照|在).{0,20}"
                         r"(?:资料|文档|手册|原文|总结|笔记|这份|那份|第.{1,5}章)|"
                         r"(?:资料|文档|手册|原文|笔记|纪要|样例).{0,10}(?:里|中).{0,12}(?:怎么|什么|查|说)",
    "chat.recall": r"(?:还)?记得.{0,16}(?:我|之前|上次|偏好)|上次说我喜欢什么|我之前怎么说",
    "chat.social": r"聊聊天|陪我(?:说|聊|一会)|说点轻松|讲个故事|换个话题|我今天有点累|"
                   r"^(?:你好|在吗|小七|早上好|晚安|谢谢)[呀啊哦]?$",
}
ACTIONS = frozenset((*PATTERNS, "chat.explain", "teach.ask"))
COMPILED = {key: re.compile(value) for key, value in PATTERNS.items()}
QUOTE = re.compile(
    r"""「[^」]*」|『[^』]*』|“[^”]*”|‘[^’]*’|《[^》]*》|`[^`]*`|"[^"\n]*"|"""
    r"(?<![A-Za-z0-9])'[^'\n]+'(?![A-Za-z0-9])"
)
POLITE = re.compile(
    r"^(?:(?:小七|嗯|呃|那个|好)[,，、\s]*|(?:麻烦你?|请你?|帮我|能不能|可以)\s*)+"
)
GENERAL = re.compile(
    r"(?:(?:不用|不需要|无需)(?=(?:我的|我导入的|指定)?(?:资料|原文|知识库|库))|"
    r"(?:(?:这(?:次|一?轮)|本轮)\s*(?:先)?不|不用|不要|别|不必|不需要|无需)"
    r"(?:查阅|查询|查|检索|使用|用|参考|阅读|看|引用))"
    r"(?:我的|我导入的|指定)?(?:资料|原文|知识库|库)"
)
MATERIAL_ONLY = re.compile(
    r"(?:只|仅)(?:使用|用|按|依据|根据|基于|参考|参照).{0,30}(?:资料|原文|文档|手册|总结|《)"
)
NAMED_SOURCE = re.compile(
    r"^(?:(?:请|仅|只)\s*)?(?:按照?|依据|根据|基于|依照|参照|以|(?P<use>使用|用))"
    r"\s*(?P<title>[^，,。；;！？?!]{1,120}?)"
    r"(?:为(?:准|依据|参考))?\s*(?:[，,]\s*)?"
    r"(?:回答|作答|解释|列出|写出|生成|"
    r"(?:做|整理成)(?:一份|一张|一个|个)?(?:对照表|表格|清单|提纲))"
)
MATERIAL_FILE_NAME = re.compile(r"\.(?:md|markdown|html?|pdf|docx|txt)$", re.IGNORECASE)
REPLY_STYLE = re.compile(
    r"^(?:以下|下列|上面|这个|指定的)?(?:步骤|格式|顺序|要求)|"
    r"^(?:你|自己|常识|一般知识)|(?:角度|视角|方式|形式|语气|语言|语种|为主|为例)$|"
    r"^(?:Markdown|JSON|YAML|CSV|XML|(?:简体|繁体)?中文|英文|英语|纯文本|表格|列表|要点)$",
    re.IGNORECASE,
)
NEGATIVE = re.compile(
    r"^(?:(?:但(?:是)?|不过|只是)\s*)?(?:(?:我们?|你们?)\s*)?"
    r"(?:先|也|还是|并)?(?:不要|不用|先别|别|暂不|不需要|不打算|不想|"
    r"不(?:再)?(?=重建|重新建|整理|导入|上传|发起|开始|重试))(?:再)?"
)
REPORTED = re.compile(
    r"^(?:旁边的|刚才那位)?(?:他|她|老师|同学|同事|别人|题干|文件|文档|原文|书上)"
    r".{0,8}?(?:说|写着|建议|提到|要求)"
)
REPORT_SWITCH = re.compile(r"[，,。；;]\s*(?=(?:(?:但(?:是)?|不过)\s*)?(?:我|请你))")
QUESTION = re.compile(
    r"什么意思|是什么|是啥|是什么意思|怎么(?:做|开始|操作|重建|退出)|如何|怎么用|为什么"
)
ASSESSMENT_PHASES = frozenset(("question", "assessment", "assessing", "feedback", "type_selection"))
ASSESSMENT_QUESTION = re.compile(r"为什么|怎么理解|解释|什么意思|我不懂|讲讲|区别|[?？]")
WEAK_INTENT = re.compile(
    r"(?:还没|没)(?:收尾|讲完|学完).{0,14}(?:课|节)|"
    r"(?:学习清单|课程|课上).{0,14}(?:先挑|接起来|走了多少|到什么程度)|"
    r"(?:作者|文中).{0,10}(?:给了什么建议|主张什么|怎么看)|"
    r"想找.{0,8}说两句"
)
TASK_KINDS = {
    "rebuild": r"索引|重建",
    "evaluation": r"评测",
    "organization": r"知识点|知识整理|整理",
    "retry": r"重试",
    "ingestion": r"导入|上传|入库",
}
TARGET_END = re.compile(
    r"(?:里|中)(?:的|怎么|讲|写|说)|(?:回答|解释|讲讲|查找|核对|做一|做个|"
    r"给我|给出|并给|并标|写一|整理成|做成|做对照表|做一张|做个表|的原文|"
    r"的出处|的索引|的任务|的进度)"
)
GENERIC_TARGET = frozenset((
    "", "资料", "我的资料", "本地资料", "知识库", "文档", "我的文档", "原文",
    "当前资料", "这份", "这份资料", "这篇", "这篇资料", "它", "这段", "这章", "这一章",
    "这个章节", "这一份", "刚才的资料", "刚才那份", "吧", "一下",
))
CONFIRM = re.compile(r"^(?:就它|就这份|就这个|确认(?:使用)?|可以|好的|是的|确定|选它|选这份)$")
CANCEL_PENDING = re.compile(r"^(?:取消|不用选了|算了)$")
RESUME_PAUSED = re.compile(r"(?:上次|上回|刚才|之前|上节|原来的)|^接着学习?$")


def _plain(text):
    normalized = unicodedata.normalize("NFKC", text).strip().strip(" 。！!？?")
    confirmation = re.sub(r"^小七[,，、\s]*", "", normalized)
    if CONFIRM.fullmatch(confirmation):
        return confirmation
    return POLITE.sub("", normalized).strip(" 。！!？?")


def _result(action, decision="reply", *, target=None, reason="rule", **extra):
    return {
        "route": action.split(".")[0] if action else None,
        "action": action,
        "decision": decision,
        "target_text": target,
        "constraints": {},
        "reason_code": reason,
        **extra,
    }


def _outside_quotes(text):
    return QUOTE.sub(lambda token: " " * len(token[0]), text)


def _named_source(text):
    match = NAMED_SOURCE.match(text)
    if match is None:
        return None
    title = match["title"].strip()
    if match["use"] and not (QUOTE.fullmatch(title) or MATERIAL_FILE_NAME.search(title)):
        return None
    return title if not REPLY_STYLE.search(title) else None


def _target(text, *, teach=False):
    if teach:
        match = COMPILED["teach.start"].search(text)
        if match:
            value = text[match.end():]
            if not value and "章开始学" in match.group():
                value = match.group().removeprefix("从").removesuffix("开始学")
        else:
            value = ""
    else:
        quoted = re.search(r"《([^》]+)》", text)
        if quoted:
            return quoted[1]
        named_source = _named_source(text)
        match = re.search(
            r"(?:按|根据|基于|依据|依照|结合|对照|看看|查找|查一下|参考|参照|只用|仅用)\s*(.+)",
            text,
        )
        value = named_source or (match[1] if match else text)
        value = TARGET_END.split(value, maxsplit=1)[0]
        value = re.sub(r"^(?:我的|我导入的|仅|只|那份|那篇|文档[《「“])", "", value).strip()
        if not (named_source or match or re.search(r"(?:手册|纪要|样例|总结|笔记|文档)", value)):
            return None
    value = re.sub(r"^\s*(?:一下|一学|一下子)\s*", "", value)
    value = re.split(r"[，,。；;!！?？]", value, maxsplit=1)[0]
    value = value.strip(" 《》「」『』“”\"'").removesuffix("吧").strip()
    return value[:160] if value not in GENERIC_TARGET else None


def _task(text, action, kind):
    uuid = re.search(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", text)
    quoted = QUOTE.search(text)
    if uuid:
        target = uuid[0]
    elif quoted:
        target = quoted[0][1:-1]
    else:
        match = re.search(r"(?:重建|重做|给|把|查|对|整理|上传|导入)\s*(.+?)"
                          r"(?:重建(?:一下)?索引|的索引|的知识点|的任务|的进度|索引)", text)
        target = match[1].strip() if match else None
    if target in GENERIC_TARGET:
        target = None
    decision = "preview" if action == "task.prepare" else "open_entry"
    return _result(
        action, decision, target=target, constraints={"task_kind": kind},
        message=("请核对操作和目标，再到对应入口确认。" if action == "task.prepare"
                 else "请选择要查看的任务。"),
    )


def _classify_one(text, *, scope, learning, learning_phase, pending_choice):
    words = _outside_quotes(text)
    general = bool(GENERAL.search(words))
    # Keep the affirmative target text aligned with the masked command.
    clauses = list(re.finditer(r"[，,。；;]\s*([^，,。；;]+)", words))
    for clause in reversed(clauses):
        if NEGATIVE.match(clause[1]):
            text = text[:clause.start()] + text[clause.end():]
    words = _outside_quotes(text).strip()
    quoted_title = bool(re.search(r"《[^》]+》", text))
    named_source = _named_source(text)
    if general:
        words = GENERAL.sub("", words).lstrip(" ,，。")
    if pending_choice and CANCEL_PENDING.fullmatch(words):
        return _result(None, "open_entry", reason="cancel_pending")
    if CONFIRM.fullmatch(words):
        return _result(
            None, "open_entry" if pending_choice else "ask",
            reason="confirm_pending" if pending_choice else "no_pending",
            message="请先选择要确认的操作。" if not pending_choice else None,
        )
    if re.fullmatch(r"继续|接着|再来一遍|就按之前的|再试一次|别停", words):
        return _result(
            None, "ask", reason="explicit_clarification", message="继续刚才的交流，还是继续学习？"
        )
    if NEGATIVE.match(words):
        return _result("chat.explain", reason="negated_action")
    # Only an imperative outside quotation can open a workflow. Questions about
    # a command remain explanations, including in a learning conversation.
    explanatory = bool(QUESTION.search(words)) and not re.search(
        r"^(?:按|根据|基于|依照|参照|结合|仅|只)|给.{0,4}出处", words
    )
    task_status = COMPILED["task.status"].search(words)
    if task_status and not explanatory:
        kind = next(
            (name for name, pattern in TASK_KINDS.items() if re.search(pattern, words)), None
        )
        return _task(text, "task.status", kind)

    for action, pattern in COMPILED.items():
        match = pattern.search(words)
        direct_material = action == "chat.ask_material" and (
            named_source or quoted_title and re.match(
                r"^(?:仅|只)?(?:按|以|根据|基于|依据|依照|参照|对照|结合|查一下|看看|参考)",
                words,
            )
        )
        if (not match and not direct_material) or action == "task.status":
            continue
        if action.startswith("teach.") and (
            explanatory and action != "teach.recommend" or
            action == "teach.answer" and ASSESSMENT_QUESTION.search(words)
        ):
            continue
        if action == "teach.return_to_chat":
            return _result(action, "open_entry") if learning else _result("chat.social")
        if action == "teach.start":
            if re.search(r"学会.{0,18}(?:之前|以后|之后)|(?:想知道|听说).{0,10}带我学", words):
                continue
            return _result(
                action, "show_candidates", target=_target(text, teach=True),
                message="请选择要学习的资料。",
            )
        if action == "teach.resume":
            target = text[match.end():].strip(" 《》「」『』“”\"'").removesuffix("吧").strip()
            return _result(
                action, "open_entry", target=target[:160] if target not in GENERIC_TARGET else None,
            )
        if action == "teach.assess" and not learning:
            return _result(action, "ask", reason="learning_required", message="请先选择学习资料。")
        if action == "teach.answer":
            if not learning or learning_phase not in ASSESSMENT_PHASES:
                return _result("chat.explain")
            answer_mode = "submit" if "提交" in words or "确认" in words else "draft"
            return _result(
                action, "open_entry", constraints={"answer_mode": answer_mode},
            )
        if action.startswith("teach."):
            return _result(action, "open_entry")
        if action == "task.prepare":
            if explanatory:
                continue
            return _task(text, action, match.lastgroup)
        if action in ("chat.ask_material", "chat.source", "task.deliver"):
            explicit = (
                quoted_title or named_source or COMPILED["chat.ask_material"].search(words)
                or re.search(
                    r"(?:仅|只|按|根据|基于|从|查|结合|出处|原文).{0,15}(?:资料|文档|原文|手册|纪要)",
                    words,
                )
            )
            target = _target(text) if explicit and not general else None
            constraints = {"source_mode": "general_only"} if general else {}
            if not general and (
                MATERIAL_ONLY.search(text) or named_source and re.match(r"^(?:只|仅)", words)
            ):
                constraints["source_mode"] = "material_only"
            if action == "chat.source" and not target and scope and not general:
                return _result(action, "open_entry", constraints=constraints)
            needs_scope = not general and (
                explicit or action in ("chat.ask_material", "chat.source")
            ) and (not scope or target is not None)
            return _result(
                action, "show_candidates" if needs_scope else "reply",
                target=target, constraints=constraints,
                message="请选择用于回答的资料。" if needs_scope else None,
            )
        return _result(action, constraints={"source_mode": "general_only"} if general else {})

    reason = "learning_context" if learning and not general else "ordinary_reply"
    if not general and WEAK_INTENT.search(words):
        reason = "ambiguous"
    return _result(
        "teach.ask" if learning and not general else "chat.explain",
        "open_entry" if learning and not general else "reply",
        constraints={"source_mode": "general_only"} if general else {},
        reason=reason,
    )


def classify(user_text, *, scope=None, learning=None, learning_phase=None, pending_choice=False):
    text = _plain(user_text)
    masked = _outside_quotes(text)
    corrections = list(re.finditer(r"[，,。；;]\s*(?:不对|改成|我是说|算了)[，,:：\s]*", masked))
    if corrections:
        text = text[corrections[-1].end():]
        masked = _outside_quotes(text)
    context = {
        "scope": scope,
        "learning": learning,
        "learning_phase": learning_phase,
        "pending_choice": pending_choice,
    }
    reported = REPORTED.match(masked)
    if reported:
        direct = REPORT_SWITCH.search(masked, reported.end())
        if not direct:
            return _result(
                "teach.ask" if learning else "chat.explain",
                "open_entry" if learning else "reply",
                reason="reported_speech",
            )
        text = text[direct.end():]
        masked = _outside_quotes(text)
    sequence = re.search(r"[，,。；;]\s*(?:再|然后|顺便|接着)\s*", masked)
    if sequence:
        first_text = text[:sequence.start()].removeprefix("先")
        first = _classify_one(first_text, **context)
        second_text = text[sequence.end():]
        second = _classify_one(second_text, **context)
        if first["reason_code"] == "negated_action":
            return second
        if second["reason_code"] == "negated_action":
            return {**first, "reply_text": first_text}
        if first["route"] in ("chat", "task") and second["decision"] == "preview":
            return {
                **first, "reply_text": first_text, "next": {**second, "reply_text": second_text},
            }
    boundary = re.search(r"[，,。；;]\s*", masked)
    if boundary:
        first_words = masked[:boundary.start()]
        second_text = text[boundary.end():].strip()
        if NEGATIVE.match(first_words) and not GENERAL.search(first_words):
            return _classify_one(second_text, **context)
        if learning and learning_phase in ASSESSMENT_PHASES:
            first_text = text[:boundary.start()].strip()
            draft = _classify_one(first_text, **context)
            if draft["constraints"].get("answer_mode") == "draft" and (
                ASSESSMENT_QUESTION.search(masked[boundary.end():])
            ):
                followup = _result("teach.ask", "open_entry", reply_text=second_text)
                return {**draft, "reply_text": first_text, "next": followup}
    return _classify_one(text, **context)


def resolve_candidates(request, action, target, scope, learning, task_kind):
    from app.intent_catalog import resolve_candidates as resolve

    return resolve(request, action, target, scope, learning, task_kind)


MODEL_PROMPT = (
    "你是小七的意图分类器。只输出 JSON 对象，字段 action、target_text。"
    "target_text 必须是本轮原话中的连续片段，无法辨认时使用 null。"
    "只选择给定动作，区分单次讲解、正式学习和交付物；不能执行操作，也不生成标识。"
    "尊重否定、转述和命令引用。无法判断时 action 为 null。"
)
MODEL_ACTIONS = frozenset((
    "chat.explain", "chat.social", "chat.ask_material", "chat.source", "chat.recall",
    "teach.start", "teach.progress", "teach.resume", "teach.review", "teach.recommend",
    "task.deliver", "task.status",
))


def _model_result(value, text, *, scope, learning):
    if not isinstance(value, dict) or set(value) - {"action", "target_text"}:
        return None
    action, target = value.get("action"), value.get("target_text")
    if not isinstance(action, str) or action not in MODEL_ACTIONS:
        return None
    if target is not None and (
        not isinstance(target, str) or not target.strip() or target not in text or len(target) > 160
    ):
        return None
    if action in ("teach.start", "teach.resume"):
        return _result(action, "show_candidates", target=target, reason="model")
    if action.startswith("teach.") or action == "task.status":
        return _result(action, "open_entry", target=target, reason="model")
    if action in ("chat.ask_material", "chat.source") and (not scope or target):
        return _result(action, "show_candidates", target=target, reason="model")
    if action in ("chat.explain", "chat.social") and learning:
        return _result("teach.ask", "open_entry", reason="model")
    return _result(action, reason="model")


async def decide(
    request, user_text, *, scope=None, learning=None, learning_phase=None,
    pending_choice=False, paused_record_id=None, model: Model | None = None,
    timeout=INTENT_TIMEOUT, channel="text",
):
    from app.demo import DemoError

    start = monotonic()
    context = {
        "scope": scope, "learning": learning, "learning_phase": learning_phase,
        "pending_choice": pending_choice,
    }
    result = classify(user_text, **context)

    async def resolve(item):
        action = item["action"]
        if action is None:
            return
        kind = item["constraints"].get("task_kind")
        needs_lookup = (
            item["decision"] == "show_candidates" or action in (
                "teach.resume", "teach.progress", "teach.review", "task.status",
            ) or action == "task.prepare" and kind in ("rebuild", "organization", "retry")
        )
        if not needs_lookup:
            return
        use_paused = (
            paused_record_id is not None and not learning and action == "teach.resume"
            and not item["target_text"] and RESUME_PAUSED.search(_outside_quotes(_plain(user_text)))
        )
        lookup_learning = {"record_id": paused_record_id} if use_paused else learning
        values = await asyncio.to_thread(
            resolve_candidates, request, action, item["target_text"], scope, lookup_learning, kind,
        )
        exact = len(values) == 1 and values[0].get("_exact_target") is True
        values = [
            {key: value for key, value in candidate.items() if key != "_exact_target"}
            for candidate in values[:3]
        ]
        item["options"] = values
        if action in ("chat.ask_material", "chat.source", "task.deliver") and scope and exact:
            def identities(value):
                return {
                    (item["document_id"], item["parse_version"], item.get("chapter_id"))
                    for item in value.get("documents", [])
                }

            identified = identities(values[0].get("scope") or {})
            if identified and identified == identities(scope):
                item.update(decision="reply", reason_code="scope_matches", message=None)
                item.pop("options", None)
                return
        if action == "task.status" or action in ("teach.resume", "teach.progress", "teach.review"):
            if len(values) == 1:
                item["entity"] = values[0]
            elif len(values) > 1:
                item["decision"] = "show_candidates"
            else:
                unavailable = {
                    "task.status": (
                        "no_matching_task", "没有找到匹配的任务，你可以到已有任务列表查看。",
                    ),
                    "teach.resume": (
                        "no_resumable_learning", "没有找到可继续的学习记录，请重新选择学习资料。",
                    ),
                    "teach.progress": ("no_learning_progress", "没有找到匹配的学习进度。"),
                    "teach.review": ("no_learning_feedback", "没有找到可复盘的评阅记录。"),
                }
                reason, message = unavailable[action]
                item.update(decision="ask", reason_code=reason, message=message)
                if action == "task.status":
                    from app.intent_catalog import task_center_candidate

                    if entry := task_center_candidate(request):
                        item["entity"] = entry
        if action == "task.prepare":
            if len(values) == 1:
                item["entity"] = values[0]
            elif values:
                item["decision"] = "show_candidates"
            else:
                missing = "任务号或任务名称" if kind == "retry" else "资料名称"
                item.update(
                    decision="ask",
                    reason_code="no_task_target",
                    message=f"没有找到可用目标，请补充或修改{missing}后再试。",
                )

    primary_resolved = False
    try:
        async with asyncio.timeout(timeout):
            if model is not None and result["reason_code"] == "ambiguous":
                try:
                    suggestion = await model(MODEL_PROMPT, {
                        "text": user_text,
                        "has_scope": bool(scope),
                        "learning_phase": learning_phase if learning else None,
                        "allowed_actions": sorted(MODEL_ACTIONS),
                    })
                except (DemoError, ValueError, OSError):
                    suggestion = None
                classified = _model_result(suggestion, user_text, scope=scope, learning=learning)
                if classified is not None:
                    result = classified
            await resolve(result)
            primary_resolved = True
            if next_step := result.get("next"):
                if result["decision"] == "show_candidates":
                    next_step.update(
                        decision="ask", reason_code="after_scope_selection",
                        message="选定资料并完成回答后，再确认后续任务。",
                    )
                else:
                    await resolve(next_step)
    except (TimeoutError, DemoError, OSError) as error:
        reason = "intent_timeout" if isinstance(error, TimeoutError) else "catalog_unavailable"
        failed = result["next"] if primary_resolved and result.get("next") else result
        fallback = _result(
            failed["action"], "ask", reason=reason, target=failed["target_text"],
            message="暂时无法完成判断，请重试或使用现有功能入口。",
        )
        if failed is result:
            result = fallback
        else:
            result["next"] = fallback
    logger.info(
        "intent_decision version=%s channel=%s route=%s action=%s decision=%s reason=%s "
        "candidates=%d elapsed_ms=%d",
        RULE_VERSION, channel, result["route"], result["action"], result["decision"],
        result["reason_code"], len(result.get("options", ())), int((monotonic() - start) * 1000),
    )
    return result


class LearningBinding(BaseModel):
    record_id: UUID
    revision: int = Field(ge=0)


class IntentInput(BaseModel):
    user_text: str = Field(min_length=1, max_length=4000)
    scope: dict | None = None
    learning: LearningBinding | None = None
    paused_record_id: UUID | None = None
    learning_phase: str | None = Field(default=None, max_length=80)
    pending_choice: bool = False
