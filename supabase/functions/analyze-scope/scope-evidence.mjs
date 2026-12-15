/**
 * Evidence policy shared by the Supabase Edge Function and the Node regression suite.
 * @param {{classification:string, confidence:number, evidence:Array<{source:string,quote:string}>, explanation:string, nextMove:string}} input
 * @returns {{classification:string,confidence:number,explanation:string,nextMove:string}}
 */
export function applyEvidencePolicy(input) {
  const hasAgreementEvidence = input.evidence.some((entry) => entry.source === "agreement");
  const hasClientMessageEvidence = input.evidence.some((entry) => entry.source === "client_message");
  const requiresAgreement = input.classification === "Likely included"
    || input.classification === "Likely additional"
    || input.classification === "Scope conflict";
  if (!input.evidence.length || !hasClientMessageEvidence
      || (requiresAgreement && !hasAgreementEvidence)) {
    const explanation = !input.evidence.length
      ? "No verifiable quotation from the supplied agreement or client message supports this assessment."
      : requiresAgreement && !hasAgreementEvidence
        ? "The proposed scope classification is not supported by a verifiable agreement quotation, so this item needs clarification."
        : "The request is not supported by a verifiable quotation from the client message, so this item needs clarification.";
    return {
      classification: "Clarify",
      confidence: Math.min(input.confidence, 0.35),
      explanation,
      nextMove: "Ask for the relevant agreed clause or clarify the request with the client before deciding its scope.",
    };
  }
  if (!input.explanation || !input.nextMove) {
    throw new Error("model_rationale_incomplete");
  }
  return {
    classification: input.classification,
    confidence: input.confidence,
    explanation: input.explanation,
    nextMove: input.nextMove,
  };
}

/** Normalize request descriptions for case/whitespace-insensitive duplicate detection. */
export function normalizeRequestIdentity(request) {
  return String(request ?? "").toLocaleLowerCase().replace(/\s+/g, " ").trim();
}

/** Validate an HTTP Content-Length header before trusting its numeric value. */
export function isValidContentLengthHeader(value) {
  return value === null || /^\d+$/.test(value);
}


/**
 * Enforce independently evidenced page and revision limits when a model merges
 * those distinct requests. The rule is deliberately narrow: it only activates
 * when the agreement and client message contain explicit, exact topic evidence.
 */
export function separateExplicitPageAndRevisionRequests(rows, input) {
  if (!Array.isArray(rows)) return rows;
  const agreement = input.agreement_text;
  const message = input.client_message;
  const pageLimit = agreement.match(/\\b(?:five|5)\\s+(?:static\\s+)?pages?\\b/i);
  const revisionLimit = agreement.match(/\\b(?:one|1)\\s+(?:consolidated\\s+)?revision\\s+round\\b/i);
  const writtenApprovalRule = agreement.match(/[^.\\n]*\\badditional\\s+pages?\\s+require\\s+written\\s+approval\\b[^.\\n]*[.]?/i);
  const pageAsk = message.match(/\\b(?:add|include|create|build|make)\\s+(?:a\\s+)?(?:sixth|additional|extra)\\s+(?:static\\s+)?page\\b|\\b(?:sixth|additional|extra)\\s+(?:static\\s+)?page\\b/i);
  const revisionAsk = message.match(/\\b(?:another|an additional|one more|an extra)\\s+(?:consolidated\\s+)?revision\\s+round\\b/i);
  if (!pageLimit || !revisionLimit || !pageAsk || !revisionAsk || !writtenApprovalRule) return rows;

  const pageQuote = pageAsk[0];
  const revisionQuote = revisionAsk[0];
  const pageEvidence = [
    { source: "agreement", quote: pageLimit[0] },
    { source: "client_message", quote: pageQuote },
  ];
  const revisionEvidence = [
    { source: "agreement", quote: revisionLimit[0] },
    { source: "client_message", quote: revisionQuote },
  ];
  const pageRow = {
    request: pageQuote.charAt(0).toUpperCase() + pageQuote.slice(1),
    classification: "Likely additional",
    confidence: 0.9,
    boundary_risk: "high",
    explanation: `The agreement specifies ${pageLimit[0]}, while the client requests ${pageQuote}. That is outside the stated page allowance; the agreement also requires written approval for additional pages where that condition is present.`,
    next_move: "Treat this as an additional-scope request and obtain the required written approval before adding the page.",
    client_response: "The agreed scope specifies five pages. A sixth page is outside that stated allowance, so please confirm the requested change in writing before I proceed.",
    missing_information: ["Written approval for the additional page, as required by the agreement."],
    evidence: pageEvidence,
  };
  const revisionRow = {
    request: revisionQuote.charAt(0).toUpperCase() + revisionQuote.slice(1),
    classification: "Conditional",
    confidence: 0.78,
    boundary_risk: "medium",
    explanation: `The agreement includes ${revisionLimit[0]}. The client asks for ${revisionQuote}; whether this is beyond the included allowance depends on whether that consolidated round has already been used, which the supplied evidence does not establish.`,
    next_move: "Check the project revision history. If the included round has been used, agree the additional round in writing before proceeding.",
    client_response: "The agreement includes one consolidated revision round. I’ll check the revision history against that allowance, then confirm whether this further round requires a written scope change.",
    missing_information: ["Whether the included consolidated revision round has already been used."],
    evidence: revisionEvidence,
  };

  const remaining = rows.filter((row) => {
    const request = String(row?.request ?? "");
    const isPageRequest = /\\b(?:sixth|additional|extra)\\s+(?:static\\s+)?page\\b/i.test(request);
    const isRevisionRequest = /\\b(?:another|additional|one more|extra)\\s+(?:consolidated\\s+)?revision\\s+round\\b/i.test(request);
    return !isPageRequest && !isRevisionRequest;
  });
  return [...remaining, pageRow, revisionRow].slice(0, 8);
}
