# Offline Arabic search trial

Run from the desktop checkout with Ruby and Bundler. The comparison reads a closed copy of a fully indexed library. Only the folder containing `library.sqlite3` is needed. Let Desktop finish building the Arabic index before making the copy. The tool builds the pinned extension and checks that both indexes are ready.

## Compare

Prepare a UTF-8 JSON array of evaluation queries. Each query needs a `sensitive` flag. Optional filters use the same string values as Downloads. Use at most 160 characters and 12 words. These examples are development controls.

```json
[
  {"q": "حفظ قرآن", "sensitive": false},
  {"q": "أصول فقه", "sensitive": true},
  {"q": "طلب علم", "sensitive": false, "params": {"duration_min": "120", "speaker_ids[]": "2,3"}}
]
```

```sh
bundle exec ruby bin/search-trial compare /path/to/Library /path/to/queries.json /path/to/new-run
```

Use a new output directory outside the checkout. Both files contain transcript text. Use only material cleared for the evaluation.

- Keep `run.json` private. It records the runtime, database and source hashes, filters, ordered results, additions and highlights. Match passages across runs using media ID, language, start time and text hash. The opaque review IDs change on each run.
- Give assessors only `judgments.json`. The shuffled sheet contains the query, passage, opaque ID and a blank relevance field. The pool combines the top 20 from each method. An addition means a passage newly visible in the top 20, including one promoted from a lower position. Assessors should judge the passage in context and flag ambiguous cases for adjudication. Resolve disagreements before scoring. Change only `relevant` to JSON `true` or `false`.

**A** uses the original normalized whole-word index. **B** uses the default Arabic tokenizer. Each requires the indexed words to occur in one timed passage, in any order. The Arabic tokenizer can discard stopwords and match words with the same stem. The results locate text in a transcript. They cannot determine the speaker’s conclusion.

## Score

```sh
bundle exec ruby bin/search-trial score /path/to/new-run/run.json /path/to/new-run/judgments.json
```

The scorer rejects missing, duplicated, changed or unjudged passages. Each query with additions contributes equally to their mean precision. The one-sided 95% lower bound uses the fifth percentile of 10,000 whole-query resamples with seed 13. A perfect sample uses the exact binomial lower bound. Pooled recall at 20 covers sparse queries with a relevant passage and cannot count relevant passages missed by both methods. Precision at 10 always divides by ten. First relevant ranks are A/B pairs in input order with `null` for a miss.

The numeric checks require 60 or more independent queries with distinct normalized wording, at least 30 with additions, mean added precision of at least 90%, a lower bound of at least 85%, higher pooled recall and zero new sensitive errors. The program can check distinct wording. Assessors must establish independence, sensitivity and relevance. Freeze the rules before judging and reserve fresh media for each new evaluation.

## Reproduce the development checks

```sh
bundle exec ruby test/arabic_search_test.rb
bundle exec ruby test/search_trial_test.rb
bundle exec ruby bin/benchmark-search
```

The benchmark generates one million timed passages in a temporary database and measures 100 warm first-page requests per method, plus individual page 20 and filter requests. It uses repeated synthetic sentences to stress common words, selective filters and rare spellings. Set `LECTURES=10 RUNS=7` for a quick check. Use `bin/benchmark` separately for app startup and rendered pages.
