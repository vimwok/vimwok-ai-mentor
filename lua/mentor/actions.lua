return {
  function_info = {
    command = "function",
    plug = "Function",
    focus = "function",
    references = true,
    question = "Що робить ця функція, хто її викликає і навіщо?",
    instruction = "Explain this enclosing function's purpose, inputs, outputs and role. Use the supplied references to identify actual calls and why they occur. Distinguish calls from other references, and say when callers are unknown.",
  },
  symbol = {
    command = "symbol",
    plug = "Symbol",
    focus = "symbol",
    references = true,
    question = "Що це за символ і як він пов’язаний із цим кодом?",
    instruction = "Explain the exact symbol at the captured cursor, its definition, and how it is used here and in the supplied references. Distinguish evidence from inference. If no symbol or definition is available, say so and explain only what the local code supports.",
  },
  function_review = {
    command = "function-review",
    plug = "FunctionReview",
    focus = "function",
    question = "Зроби рев’ю цієї функції.",
    instruction = "Review the enclosing function or explicit selection for correctness, edge cases and resource lifetime. Give up to three actionable findings with file and line, impact and a way to verify each. Say if the evidence supports no findings.",
  },
  tests = {
    command = "tests",
    plug = "Tests",
    focus = "function",
    question = "Які тести найкраще перевірять цю функцію?",
    instruction = "Suggest up to three high-value tests for the enclosing function or selection. Give concrete inputs, expected outcomes and the contract each case verifies. Mark assumptions and never claim the tests were run.",
  },
  discuss = {
    command = "discuss",
    instruction = "Answer the current developer question directly. Use recent dialogue to resolve follow-ups and use the current code snapshot for source claims. Ask one focused question if clarification is needed.",
  },
  write = {
    command = "write",
    instruction = "Propose the requested standalone top-level code for the current file, matching its language and style. Put the complete snippet in exactly one fenced Markdown code block. Include only lines to insert at the supplied boundary. If there is no boundary, provide the standalone snippet for display. Keep existing declarations, package statements, and imports out of the block. If imports or edits elsewhere are required, explain them in prose. If the request is unclear or requires rewriting existing code, ask a focused question and omit the code block.",
  },
}
