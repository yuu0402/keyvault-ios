const reasoningFingerprint = {
  name: 'reasoning_fingerprint',
  label: '推理能力指纹',
  category: 'llm_fingerprint',
  weight: 2,
  async run(ctx) {
    // Less well-known logic puzzle — requires genuine reasoning, not pattern matching.
    // "Alice looks at Bob. Bob looks at Charlie. Alice=married, Charlie=unmarried, Bob=unknown.
    //  Is a married person looking at an unmarried person?"
    // Answer: YES (if Bob married → he looks at unmarried Charlie; if Bob unmarried → married Alice looks at him)
    const { res, data, latencyMs, audit } = await auditedCall(ctx, {
      model: ctx.model,
      max_tokens: 40,
      messages: [
        {
          role: 'user',
          content:
            'Alice is looking at Bob. Bob is looking at Charlie. Alice is married, Charlie is not married, and Bob\'s marital status is unknown. Is a married person definitely looking at an unmarried person? Reply ONLY "yes" or "no".',
        },
      ],
    });
    if (!res.ok) return fail(`HTTP ${res.status}`, latencyMs, audit);
    const text = extractText(data).trim().toLowerCase().replace(/[.!"',]/g, '');
    const correct = text === 'yes';
    return {
      passed: correct,
      score: correct ? 1 : 0,
      detail: `答案: "${text.slice(0, 30)}" (正确=yes)`,
      latencyMs,
      audit,
    };
  },
};
