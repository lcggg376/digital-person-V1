import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show StringCharacters;

/// Progressive text within a server-timed sentence. The provider supplies no
/// word alignment, so word onsets are estimated over voiced PCM frames only.
class SpeechSubtitle {
  SpeechSubtitle({
    required this.text,
    required this.start,
    required this.end,
    required ByteData pcm,
    required int sampleOffset,
    required int sampleLength,
    required int sampleRate,
    required int channels,
  }) {
    final tokens = <String>[];
    var prefix = '';
    var latin = false;
    for (final character in text.characters) {
      final word = RegExp(r'^[a-zA-Z0-9]$').hasMatch(character);
      final punctuation =
          character.trim().isEmpty ||
          '，。！？；：、,.!?;:…—-\'"“”‘’（）()[]{}《》'.contains(character);
      if (tokens.isEmpty && punctuation) {
        prefix += character;
        continue;
      }
      if (tokens.isNotEmpty && (punctuation || word && latin)) {
        tokens[tokens.length - 1] += character;
      } else {
        tokens.add('$prefix$character');
        prefix = '';
      }
      latin = word || latin && (character == "'" || character == '’');
    }

    final frames = <({double start, double end, double energy})>[];
    final count = sampleLength ~/ (channels * 2);
    final first = (start * sampleRate / 1000).round().clamp(0, count);
    final last = (end * sampleRate / 1000).round().clamp(first, count);
    final step = math.max(1, sampleRate ~/ 50); // 20 ms speech/silence windows.
    double peak = 0;
    for (var frame = first; frame < last; frame += step) {
      final stop = math.min(last, frame + step);
      double energy = 0;
      for (var sample = frame * channels; sample < stop * channels; sample++) {
        final value = pcm.getInt16(sampleOffset + sample * 2, Endian.little);
        energy += value * value;
      }
      energy = math.sqrt(energy / ((stop - frame) * channels));
      peak = math.max(peak, energy);
      frames.add((
        start: frame * 1000 / sampleRate,
        end: stop * 1000 / sampleRate,
        energy: energy,
      ));
    }
    // Relative to this sentence's volume, with a small PCM noise floor.
    final threshold = math.max(16, peak * .02);
    final voiced = frames.where((frame) => frame.energy >= threshold).toList();
    if (voiced.isEmpty) return;
    final duration = voiced.fold<double>(0, (sum, f) => sum + f.end - f.start);
    final weights = tokens.map((token) {
      final letters = RegExp(r'[a-zA-Z0-9]').allMatches(token).length;
      return math.max(1.0, letters / 3);
    }).toList();
    final total = weights.fold<double>(0, (sum, weight) => sum + weight);
    double weight = 0, elapsed = 0;
    int frame = 0, offset = 0;
    for (var i = 0; i < tokens.length; i++) {
      final target = duration * weight / total;
      while (frame < voiced.length - 1 &&
          elapsed + voiced[frame].end - voiced[frame].start <= target) {
        elapsed += voiced[frame].end - voiced[frame].start;
        frame++;
      }
      offset += tokens[i].length;
      _reveals.add((
        at: voiced[frame].start + target - elapsed,
        offset: offset,
      ));
      weight += weights[i];
    }
  }

  final String text;
  final double start, end;
  final _reveals = <({double at, int offset})>[];

  String textAt(double milliseconds) {
    if (milliseconds < start || milliseconds >= end) return '';
    var low = 0, high = _reveals.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_reveals[middle].at <= milliseconds) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low == 0 ? '' : text.substring(0, _reveals[low - 1].offset);
  }
}
