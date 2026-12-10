import 'dart:js_interop';

import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

class OriginalDocumentFrame extends StatefulWidget {
  const OriginalDocumentFrame({super.key, required this.uri});

  final Uri uri;

  @override
  State<OriginalDocumentFrame> createState() => _OriginalDocumentFrameState();
}

class _OriginalDocumentFrameState extends State<OriginalDocumentFrame> {
  web.HTMLIFrameElement? frame;
  bool loading = true, failed = false;

  @override
  void dispose() {
    frame?.onload = null;
    frame?.onerror = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      HtmlElementView.fromTagName(
        tagName: 'iframe',
        onElementCreated: (element) {
          final iframe = frame = element as web.HTMLIFrameElement;
          iframe
            ..title = '完整原文阅读器'
            ..referrerPolicy = 'no-referrer'
            // Development may serve the reader on a different local port.
            // Anonymous embedding preserves the parent application's isolation.
            ..setAttribute('credentialless', '')
            ..style.width = '100%'
            ..style.height = '100%'
            ..style.border = '0'
            ..onload = ((web.Event _) {
              if (mounted) setState(() => loading = false);
            }).toJS
            ..onerror = ((web.Event _) {
              if (mounted)
                setState(() {
                  loading = false;
                  failed = true;
                });
            }).toJS
            ..src = widget.uri.toString();
        },
      ),
      if (loading)
        const Align(
          alignment: Alignment.topCenter,
          child: LinearProgressIndicator(),
        ),
      if (failed) const Center(child: Text('原文未能载入，可返回重试或在新窗口打开。')),
    ],
  );
}
