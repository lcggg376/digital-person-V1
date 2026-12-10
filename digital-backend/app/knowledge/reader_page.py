"""A local, paginated reader for original documents, isolated from the app UI."""

import base64
import hashlib
from html import escape

_SCRIPT = r"""
(() => {
  const frame = document.getElementById('document');
  const paper = document.getElementById('paper');
  const viewport = document.getElementById('viewport');
  const input = document.getElementById('page-number');
  const status = document.getElementById('page-status');
  const zoom = document.getElementById('zoom');
  const pdf = frame.dataset.pdf;
  const width = Number(paper.dataset.width), height = Number(paper.dataset.height);
  let page = 1, total = Number(frame.dataset.pages) || 1, flow = null;
  function scalePaper() {
    if (pdf) return;
    const scale = zoom.value === 'fit'
      ? Math.min(1, Math.max(160, viewport.clientWidth - 32) / width)
      : Number(zoom.value);
    paper.style.width = `${width * scale}px`;
    paper.style.height = `${height * scale}px`;
    frame.style.width = `${width}px`;
    frame.style.height = `${height}px`;
    frame.style.transform = `scale(${scale})`;
  }
  function showPage(value) {
    const requested = Number(value);
    page = Math.max(1, Math.min(total, Number.isFinite(requested) ? Math.trunc(requested) : page));
    if (pdf) {
      // Native PDF viewers may ignore a fragment change while starting. A
      // distinct URL makes each requested page a fresh document navigation.
      const url = new URL(pdf, window.location.href);
      url.searchParams.set('reader_page', page);
      url.hash = `page=${page}&view=FitH&toolbar=0&navpanes=0`;
      frame.src = url.href;
    } else if (flow) {
      flow.style.transform = `translateX(-${(page - 1) * (flow.clientWidth + 48)}px)`;
    }
    input.value = String(page);
    input.max = String(total);
    status.textContent = `第 ${page} / ${total} 页`;
    for (const id of ['first', 'previous']) document.getElementById(id).disabled = page === 1;
    for (const id of ['next', 'last']) document.getElementById(id).disabled = page === total;
    viewport.scrollTop = 0;
  }
  function ready() {
    if (pdf) return;
    const doc = frame.contentDocument;
    flow = doc && doc.getElementById('pages');
    if (!flow) return;
    // The original document stays in one DOM tree: no character limits or
    // block slicing, including tables/paragraphs spanning several pages.
    total = Math.max(1, Math.ceil((flow.scrollWidth + 48) / (flow.clientWidth + 48)));
    showPage(page);
    scalePaper();
    document.getElementById('loading').hidden = true;
  }
  document.getElementById('first').onclick = () => showPage(1);
  document.getElementById('previous').onclick = () => showPage(page - 1);
  document.getElementById('next').onclick = () => showPage(page + 1);
  document.getElementById('last').onclick = () => showPage(total);
  document.getElementById('jump').onsubmit = event => {
    event.preventDefault(); showPage(input.value);
  };
  zoom.onchange = scalePaper;
  window.addEventListener('resize', scalePaper);
  window.addEventListener('keydown', event => {
    if (['INPUT', 'SELECT', 'TEXTAREA'].includes(event.target.tagName)) return;
    if (event.key === 'ArrowRight' || event.key === 'PageDown') {
      event.preventDefault(); showPage(page + 1);
    }
    if (event.key === 'ArrowLeft' || event.key === 'PageUp') {
      event.preventDefault(); showPage(page - 1);
    }
  });
  frame.addEventListener('load', ready);
  if (pdf) {
    document.getElementById('zoom-label').hidden = true;
    document.getElementById('loading').hidden = true;
    paper.classList.add('pdf');
    showPage(1);
  } else {
    scalePaper();
    ready();
  }
})();
"""

_SCRIPT_HASH = base64.b64encode(hashlib.sha256(_SCRIPT.encode()).digest()).decode()
READER_HEADERS = {
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    # The Flutter release is cross-origin isolated. Its embedded documents
    # must opt into a compatible policy, including readable error responses.
    "Cross-Origin-Embedder-Policy": "credentialless",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": (
        "default-src 'none'; "
        f"script-src 'sha256-{_SCRIPT_HASH}'; "
        "style-src 'unsafe-inline'; frame-src 'self' about:; object-src 'self'; "
        "img-src 'none'; font-src 'none'; connect-src 'none'; "
        "base-uri 'none'; form-action 'none'"
    ),
}


def render_reader(
    title,
    *,
    content_html=None,
    page_count=None,
    pdf_url=None,
    page_width=794,
    page_height=1123,
    margins=(48, 48, 48, 48),
):
    """Accept only sanitized content from original_document, never raw uploads."""
    width = max(240, min(2400, float(page_width)))
    height = max(320, min(3200, float(page_height)))
    top, right, bottom, left = [max(0, min(240, float(value))) for value in margins]
    inner_width = max(160, width - left - right)
    inner_height = max(160, height - top - bottom)
    if pdf_url:
        attributes = f'data-pdf="{escape(pdf_url, quote=True)}" data-pages="{int(page_count)}"'
        note = "按原文件页码阅读。若浏览器未显示 PDF，可直接打开原文件。"
        fallback = (
            f'<a href="{escape(pdf_url, quote=True)}" target="_blank" '
            'rel="noopener noreferrer">直接打开 PDF 原文件</a>'
        )
    else:
        inner = f"""<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<style>
html,body{{margin:0;padding:0;width:{width}px;height:{height}px;overflow:hidden;background:white;color:#17232c}}
body{{font:16px/1.7 'Microsoft YaHei','PingFang SC',sans-serif}}
#window{{position:absolute;left:{left}px;top:{top}px;width:{inner_width}px;height:{inner_height}px;overflow:hidden}}
#pages{{width:{inner_width}px;height:{inner_height}px;column-width:{inner_width}px;column-gap:48px;column-fill:auto}}
.original-document{{display:contents}}
h1,h2,h3,h4,h5,h6{{break-after:avoid;margin:0 0 .6em;line-height:1.4}}
p,ul,ol,blockquote,pre,table{{margin-top:0;margin-bottom:1em}}
p,li{{orphans:2;widows:2;overflow-wrap:anywhere}}
table{{border-collapse:collapse;max-width:100%;table-layout:fixed;width:100%}}
td,th{{border:1px solid #b7bec5;padding:6px 8px;overflow-wrap:anywhere}}
pre{{white-space:pre-wrap;overflow-wrap:anywhere;font:14px/1.6 monospace}}
blockquote{{margin-left:1em;padding-left:1em;border-left:3px solid #b7bec5}}
.page-break{{break-before:column}}
</style></head><body><div id="window"><article id="pages">
<div class="original-document">{content_html or ''}</div></article></div></body></html>"""
        attributes = f'sandbox="allow-same-origin" srcdoc="{escape(inner, quote=True)}"'
        note = "保留文字排版，按阅读版面分页；页码可能与原编辑软件不同。本次不展示图片。"
        fallback = ""
    return f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{escape(str(title))} · 完整原文</title>
<style>
*{{box-sizing:border-box}}
body{{margin:0;background:#edf1f5;color:#23303c;
font:15px/1.5 system-ui,'Microsoft YaHei',sans-serif}}
header{{background:#fff;border-bottom:1px solid #d8dfe6;padding:12px 16px}}
h1{{font-size:18px;margin:0 0 8px;overflow-wrap:anywhere}}
nav,form{{display:flex;align-items:center;gap:8px;flex-wrap:wrap}}form{{margin:0}}
button,input,select{{font:inherit;min-height:36px;border:1px solid #bdc9d5;
border-radius:6px;background:#fff;color:inherit}}
button{{padding:4px 12px;cursor:pointer}}button:disabled{{opacity:.4;cursor:default}}
input{{width:64px;padding:4px 6px}}select{{max-width:120px}}
button:focus-visible,input:focus-visible,select:focus-visible{{
outline:2px solid #176eb1;outline-offset:2px}}
#page-status{{min-width:94px}}.note{{font-size:13px;color:#536474;margin:8px 0 0}}
#viewport{{padding:16px;overflow:auto;flex:1;min-height:200px}}
body{{height:100dvh;display:flex;flex-direction:column}}
#paper{{position:relative;margin:0 auto;background:#fff;box-shadow:0 3px 16px #0002;flex-shrink:0}}
iframe{{display:block;border:0;transform-origin:top left}}
#paper.pdf{{width:100%;height:100%;min-height:480px}}.pdf iframe{{width:100%;height:100%}}
#loading{{text-align:center}}a{{color:#176eb1}}[hidden]{{display:none!important}}
@media(max-width:480px){{header{{padding:10px}}#viewport{{padding:8px}}button{{padding:4px 8px}}}}
</style></head><body>
<header><h1>{escape(str(title))}</h1>
<nav aria-label="原文翻页">
<button id="first" type="button">首页</button><button id="previous" type="button">上一页</button>
<span id="page-status" role="status" aria-live="polite">正在分页…</span>
<button id="next" type="button">下一页</button><button id="last" type="button">末页</button>
<form id="jump"><label for="page-number">页码</label>
<input id="page-number" type="number" min="1" value="1" inputmode="numeric" required>
<button type="submit">跳转</button></form>
<label id="zoom-label">缩放 <select id="zoom"><option value="fit">适合宽度</option>
<option value="1">100%</option><option value="1.25">125%</option>
<option value="1.5">150%</option></select></label>
</nav><p class="note">{note} {fallback}</p></header>
<main id="viewport"><p id="loading" role="status">正在打开原文…</p>
<div id="paper" data-width="{width}" data-height="{height}">
<iframe id="document" title="原文页面" {attributes}></iframe></div></main>
<script>{_SCRIPT}</script></body></html>"""
