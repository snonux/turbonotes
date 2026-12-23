import 'dart:typed_data';

/// fzf-style fuzzy matching of a query against note paths.
///
/// Every query character must appear in the candidate in order (case
/// insensitive). Among matches, higher scores go to consecutive runs, to
/// characters at the start of a path segment or word, and to matches in the
/// file name rather than its folders. Whitespace splits the query into terms
/// that must all match, so `proj note` finds `projects/quicknote.md`.
class FuzzyMatch {
  const FuzzyMatch(this.candidate, this.score, this.positions);

  final String candidate;
  final int score;

  /// Indices into [candidate] of the matched characters, for highlighting.
  final List<int> positions;
}

const _kMatch = 16;
const _kConsecutive = 24;
const _kBoundary = 30;
const _kFileName = 12;
const _kGapPenalty = 1;

bool _isBoundary(String s, int i) {
  if (i == 0) return true;
  final prev = s[i - 1];
  if (prev == '/' || prev == '-' || prev == '_' || prev == ' ' || prev == '.') {
    return true;
  }
  // camelCase hump.
  final c = s[i];
  return prev.toLowerCase() == prev &&
      c.toUpperCase() == c &&
      c.toLowerCase() != c;
}

/// Whether every character of [q] occurs in [lower] in order: the cheap
/// test that turns most candidates away before the scoring DP runs.
bool _isSubsequence(String q, String lower) {
  var at = 0;
  for (var j = 0; j < q.length; j++) {
    at = lower.indexOf(q[j], at);
    if (at < 0) return false;
    at++;
  }
  return true;
}

/// Scores one lower-cased term [q] against [candidate] ([lower] is it
/// lower-cased), or returns null when it does not match. A small DP over
/// candidate positions picks the best alignment rather than the greedy
/// leftmost one, so `qn` prefers the `q` and `n` that start `quick-note`
/// over earlier stray letters.
({int score, List<int> positions})? _matchTerm(
  String q,
  String candidate,
  String lower,
) {
  final n = candidate.length;
  final m = q.length;
  if (m == 0) return (score: 0, positions: const []);
  if (m > n || !_isSubsequence(q, lower)) return null;
  final fileStart = candidate.lastIndexOf('/') + 1;

  // best[j * n + i]: best score with query[0..j] matched and query[j] at i.
  const none = -1 << 30;
  final best = Int32List(m * n)..fillRange(0, m * n, none);
  final from = Int32List(m * n)..fillRange(0, m * n, -1);

  int charScore(int i) {
    var s = _kMatch;
    if (_isBoundary(candidate, i)) s += _kBoundary;
    if (i >= fileStart) s += _kFileName;
    return s;
  }

  final q0 = q.codeUnitAt(0);
  for (var i = 0; i < n; i++) {
    if (lower.codeUnitAt(i) == q0) {
      best[i] = charScore(i) - i * _kGapPenalty ~/ 4;
    }
  }
  for (var j = 1; j < m; j++) {
    final row = j * n, prevRow = row - n;
    final qj = q.codeUnitAt(j);
    var runningBest = none;
    var runningIdx = -1;
    for (var i = j; i < n; i++) {
      // Track the best predecessor strictly before i - 1 (a gap).
      final k = i - 2;
      if (k >= 0 && best[prevRow + k] != none) {
        final v = best[prevRow + k] + k * _kGapPenalty;
        if (v > runningBest) {
          runningBest = v;
          runningIdx = k;
        }
      }
      if (lower.codeUnitAt(i) != qj) continue;
      var score = none;
      var idx = -1;
      if (best[prevRow + i - 1] != none) {
        score = best[prevRow + i - 1] + _kConsecutive;
        idx = i - 1;
      }
      if (runningIdx >= 0) {
        final gapped = runningBest - (i - 1) * _kGapPenalty;
        if (gapped > score) {
          score = gapped;
          idx = runningIdx;
        }
      }
      if (idx >= 0) {
        best[row + i] = score + charScore(i);
        from[row + i] = idx;
      }
    }
  }
  final last = (m - 1) * n;
  var end = -1;
  var top = none;
  for (var i = 0; i < n; i++) {
    if (best[last + i] > top) {
      top = best[last + i];
      end = i;
    }
  }
  if (end < 0) return null;
  final positions = List<int>.filled(m, 0);
  for (var j = m - 1, i = end; j >= 0; j--) {
    positions[j] = i;
    i = from[j * n + i];
  }
  return (score: top, positions: positions);
}

/// A query split into its lower-cased terms once, to match against many
/// candidates.
class FuzzyQuery {
  FuzzyQuery(String query)
    : _terms = [
        for (final t in query.trim().split(_whitespace))
          if (t.isNotEmpty) t.toLowerCase(),
      ];

  static final _whitespace = RegExp(r'\s+');

  final List<String> _terms;

  bool get isEmpty => _terms.isEmpty;

  /// Scores [candidate] against every term, or null when one does not
  /// match.
  FuzzyMatch? match(String candidate) {
    final lower = candidate.toLowerCase();
    // Lower-casing changed the length (rare letters like `İ`): positions
    // would not line up, so match against the candidate as it is.
    final folded = lower.length == candidate.length ? lower : candidate;
    var score = 0;
    final positions = <int>{};
    for (final term in _terms) {
      final match = _matchTerm(term, candidate, folded);
      if (match == null) return null;
      score += match.score;
      positions.addAll(match.positions);
    }
    // Shorter paths win ties: `todo.md` before `archive/2023/todo-old.md`.
    score -= candidate.length ~/ 8;
    return FuzzyMatch(candidate, score, positions.toList()..sort());
  }
}

/// Scores [candidate] against all whitespace-separated terms of [query].
FuzzyMatch? fuzzyMatch(String query, String candidate) =>
    FuzzyQuery(query).match(candidate);

/// All [candidates] matching [query], best first. An empty query returns
/// every candidate in its original order.
List<FuzzyMatch> fuzzyFilter(
  String query,
  Iterable<String> candidates, {
  int? limit,
}) {
  if (query.trim().isEmpty) {
    final all = [for (final c in candidates) FuzzyMatch(c, 0, const [])];
    return limit == null ? all : all.take(limit).toList();
  }
  final q = FuzzyQuery(query);
  final matches = <FuzzyMatch>[];
  for (final c in candidates) {
    final m = q.match(c);
    if (m != null) matches.add(m);
  }
  matches.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.candidate.compareTo(b.candidate);
  });
  return limit == null ? matches : matches.take(limit).toList();
}
