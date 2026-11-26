String? savedFeedbackSpeech(Map<dynamic, dynamic> feedback) {
  final rating = feedback['rating'];
  final reason = feedback['reason'];
  final reference = feedback['reference_answer'];
  if (rating is! String || reason is! String || reference is! String) {
    return null;
  }
  return '评阅结果：$rating。理由：$reason。参考答案：$reference';
}
