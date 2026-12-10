import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import Tokenizers

// Hybrid N-gram Prompt Lookup + Native Qwen4 MTP Speculative Decoding.
// Supports greedy (temp == 0) and single-eval GPU rejection sampling (temp > 0),
// multi-turn prefix cache + MTP continuation, and Workspace/agent tool calling.

struct Qwen4MTPContinuation: @unchecked Sendable {
    let cache: [KVCache]
    let boundaryHyper: MLXArray
}

private struct NGramProposer {
    var history: [Int32]
    let maxLookback: Int = 8192

    init(promptTokens: [Int32]) {
        self.history = promptTokens
    }

    mutating func append(_ token: Int32) {
        history.append(token)
    }

    mutating func append(contentsOf tokens: [Int32]) {
        history.append(contentsOf: tokens)
    }

    /// Search backwards for the longest suffix match of length 4, 3, or 2 with at least
    /// one continuation token, returning up to `maxDraft` continuation tokens.
    func propose(maxDraft: Int) -> [Int32] {
        guard maxDraft > 0, history.count >= 4 else { return [] }
        let total = history.count
        let searchStart = max(0, total - maxLookback)
        for n in stride(from: 4, through: 2, by: -1) {
            guard total > n else { continue }
            let suffixStart = total - n
            let lastAnchor = suffixStart - 1
            guard lastAnchor >= searchStart else { continue }
            var i = lastAnchor
            while i >= searchStart {
                var matched = true
                for j in 0 ..< n {
                    if history[i + j] != history[suffixStart + j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let contStart = i + n
                    let avail = min(maxDraft, suffixStart - contStart)
                    if avail > 0 {
                        return Array(history[contStart ..< (contStart + avail)])
                    }
                }
                i -= 1
            }
        }
        return []
    }
}

/// Pure lazy GPU probability distribution with temperature scaling and optional top-p nucleus filtering.
private func filteredProbs(
    _ logits: MLXArray, temperature: Float, topP: Float
) -> MLXArray {
    let scaled = logits.asType(.float32) / temperature
    let probs = softmax(scaled, axis: -1)
    guard topP > 0 && topP < 1.0 else { return probs }
    let sortedIndices = argSort(probs, axis: -1)
    let sortedProbs = takeAlong(probs, sortedIndices, axis: -1)
    let cumProbs = cumsum(sortedProbs, axis: -1)
    // Keep tokens inside the nucleus plus the boundary token.
    let keepSorted = (cumProbs - sortedProbs) .< topP
    let filteredSorted = MLX.where(keepSorted, sortedProbs, MLXArray(Float(0)))
    let invOrder = argSort(sortedIndices, axis: -1)
    let filtered = takeAlong(filteredSorted, invOrder, axis: -1)
    return filtered / maximum(filtered.sum(axis: -1, keepDims: true), MLXArray(Float(1e-8)))
}

private func sampleLogits(
    _ logits: MLXArray, temperature: Float, topP: Float
) -> Int32 {
    if temperature <= 0 {
        let tok = argMax(logits, axis: -1)
        eval(tok)
        return tok.item(Int32.self)
    }
    let probs = filteredProbs(logits, temperature: temperature, topP: topP)
    let tok = categorical(log(maximum(probs, MLXArray(Float(1e-12)))))
    eval(tok)
    return tok.item(Int32.self)
}

func runQwen4SpeculativeGeneration(
    model: Qwen4MoEModel,
    input: LMInput,
    cache: [KVCache],
    parameters: GenerateParameters,
    context: ModelContext,
    tools: [[String: any Sendable]]?,
    cachedPrefixTokens: [Int32],
    cachedTokens: Int,
    mtpContinuation: Qwen4MTPContinuation?,
    retainText: Bool,
    onStart: (@Sendable (Int) async -> Void)?,
    onChunk: (@Sendable (String) async -> Void)?
) async throws -> (stats: MLXEngine.GenerationStats, allTokens: [Int32], mtpContinuation: Qwen4MTPContinuation?) {
    let promptTokensArray = input.text.tokens
    let promptCount = promptTokensArray.size
    let promptVec = promptTokensArray.asArray(Int32.self)
    let totalPromptTokens = cachedTokens + promptCount
    let maxTokens = parameters.maxTokens ?? 2048
    let temperature = parameters.temperature
    let topP = parameters.topP
    let prefillStep = max(64, parameters.prefillStepSize ?? 2048)

    let env = ProcessInfo.processInfo.environment
    let fixedMTPDraft = env["ROSTER_MTP_DRAFT_TOKENS"].flatMap(Int.init).map { max(1, min(6, $0)) }
    var adaptiveK = fixedMTPDraft ?? 3
    var fullAcceptStreak = 0
    var zeroAcceptStreak = 0
    let ngramMaxDraft = max(0, min(8, Int(env["ROSTER_NGRAM_MAX_DRAFT"] ?? "") ?? 5))

    var eosIds = context.configuration.eosTokenIds
    if let tokEos = context.tokenizer.eosTokenId {
        eosIds.insert(tokEos)
    }
    eosIds.insert(model.configuration.eosTokenId)

    let useMTP = model.mtp != nil && (cachedTokens == 0 || mtpContinuation != nil)
    let mtpCache: [KVCache]? = useMTP ? (mtpContinuation?.cache ?? model.mtp?.newCache()) : nil

    let toolProcessor: ToolCallProcessor? = tools.map {
        ToolCallProcessor(format: model.toolCallFormat ?? .xmlFunction, tools: $0)
    }
    var capturedCalls: [CapturedToolCall] = []

    func recordToolCall(_ call: ToolCall) {
        let rawArgs = call.function.arguments.mapValues { $0.anyValue }
        let argsJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: rawArgs) {
            argsJSON = String(decoding: data, as: UTF8.self)
        } else {
            argsJSON = "{}"
        }
        capturedCalls.append(CapturedToolCall(
            id: "call_mlx_\(UUID().uuidString)",
            name: call.function.name,
            argumentsJSON: argsJSON
        ))
    }

    if let onStart { await onStart(totalPromptTokens) }

    // 1. Prompt prefill (chunked by prefillStepSize, capturing pre-mixer hyper states if MTP active).
    let tPrefillStart = ContinuousClock.now
    var promptHyperChunks: [MLXArray] = []
    var lastLogits: MLXArray!
    var pos = 0
    while pos < promptCount {
        let end = min(pos + prefillStep, promptCount)
        let chunkIds = promptTokensArray[pos ..< end].reshaped([1, end - pos])
        if useMTP {
            let (logits, hyper) = model.forwardWithHyper(chunkIds, cache: cache, checkpoints: nil)
            promptHyperChunks.append(hyper)
            lastLogits = logits[0, -1, 0...]
            eval(hyper, lastLogits)
        } else {
            let logits = model(chunkIds, cache: cache)
            lastLogits = logits[0, -1, 0...]
            eval(lastLogits)
        }
        pos = end
    }
    let prefillDuration = ContinuousClock.now - tPrefillStart
    let prefillSec = Double(prefillDuration.components.seconds)
        + Double(prefillDuration.components.attoseconds) * 1e-18
    let promptTPS = prefillSec > 0 ? Double(promptCount) / prefillSec : 0

    // Sample first bonus token and emit immediately for minimal TTFT.
    var bonusToken = sampleLogits(lastLogits, temperature: temperature, topP: topP)
    var bonusTokenArr = MLXArray([bonusToken]).reshaped([1, 1])
    var generatedTokens: [Int32] = []
    var fullText = ""
    var emittedText = ""

    func emitPiece(_ piece: String) async {
        guard !piece.isEmpty else { return }
        if let toolProcessor {
            for output in toolProcessor.processChunkOutputs(piece) {
                switch output {
                case .response(let text):
                    if retainText { fullText += text }
                    if let onChunk, !text.isEmpty { await onChunk(text) }
                case .toolCall(let call):
                    recordToolCall(call)
                case .rejectedToolCall:
                    break
                }
            }
        } else {
            if retainText { fullText += piece }
            if let onChunk { await onChunk(piece) }
        }
    }

    func emitTokens(_ newTokens: [Int32]) async -> Bool {
        var hitStop = false
        for tok in newTokens {
            if eosIds.contains(Int(tok)) {
                hitStop = true
                break
            }
            generatedTokens.append(tok)
            if generatedTokens.count >= maxTokens {
                hitStop = true
                break
            }
        }
        let decoded = context.tokenizer.decode(tokenIds: generatedTokens.map(Int.init))
        if decoded.count > emittedText.count {
            let piece = String(decoded.dropFirst(emittedText.count))
            emittedText = decoded
            await emitPiece(piece)
        }
        return hitStop
    }

    func finishToolProcessor() async {
        guard let toolProcessor else { return }
        for output in toolProcessor.processEOSOutputs() {
            switch output {
            case .response(let text):
                if retainText { fullText += text }
                if let onChunk, !text.isEmpty { await onChunk(text) }
            case .toolCall(let call):
                recordToolCall(call)
            case .rejectedToolCall:
                break
            }
        }
    }

    let tDecodeStart = ContinuousClock.now
    var lastBoundaryHyper: MLXArray? = promptHyperChunks.last.map { $0[0..., (-1)..., 0...] }

    if await emitTokens([bonusToken]) {
        await finishToolProcessor()
        let allToks = cachedPrefixTokens + promptVec + generatedTokens
        return (
            MLXEngine.GenerationStats(
                text: fullText, toolCalls: capturedCalls, promptTokens: totalPromptTokens,
                cachedTokens: cachedTokens, predictedTokens: generatedTokens.count,
                promptTokPerSec: promptTPS, decodeTokPerSec: 0,
                reachedLimit: generatedTokens.count >= maxTokens, mtpEnabled: useMTP),
            allToks,
            nil
        )
    }

    var ngram = NGramProposer(promptTokens: cachedPrefixTokens + promptVec)
    ngram.append(bonusToken)

    // 2. Prefill or resume MTP module on GPU (zero CPU sync before round 1!).
    var mtpSeedTokenArr: MLXArray? = nil
    var mtpSeedProbs: MLXArray? = nil
    var mtpSeedHyper: MLXArray? = nil
    var pendingMTPTokens: [Int32] = []
    var pendingMTPHypers: [MLXArray] = []

    if useMTP, let mtp = model.mtp, let mCache = mtpCache, promptCount > 0 {
        let promptHyper = promptHyperChunks.count == 1
            ? promptHyperChunks[0]
            : concatenated(promptHyperChunks, axis: 1)
        let mtpIds: MLXArray
        let mtpHid: MLXArray
        if cachedTokens > 0, let cont = mtpContinuation {
            // Warm turn: pair [boundaryHyper, promptHyper] (len promptCount+1) with [promptVec, firstBonus] (len promptCount+1).
            var tokens = promptVec
            tokens.append(bonusToken)
            mtpIds = MLXArray(tokens).reshaped([1, tokens.count])
            mtpHid = concatenated([cont.boundaryHyper, promptHyper], axis: 1)
        } else {
            var shifted = Array(promptVec.dropFirst())
            shifted.append(bonusToken)
            mtpIds = MLXArray(shifted).reshaped([1, shifted.count])
            mtpHid = promptHyper
        }
        let (mixed, hyper) = mtp(
            hiddenStates: mtpHid, nextTokenIds: mtpIds,
            embedTokens: model.embedTokens, cache: mCache)
        let seedLogits = model.projectLogits(mixed[0..., (-1)..., 0...])[0, 0, 0...]
        if temperature <= 0 {
            mtpSeedTokenArr = argMax(seedLogits, axis: -1).asType(.int32).reshaped([1, 1])
            mtpSeedProbs = nil
        } else {
            let p = filteredProbs(seedLogits, temperature: temperature, topP: topP)
            mtpSeedTokenArr = categorical(log(maximum(p, MLXArray(Float(1e-12))))).asType(.int32).reshaped([1, 1])
            mtpSeedProbs = p.reshaped([1, -1])
        }
        mtpSeedHyper = hyper[0..., (-1)..., 0...]
    }

    // 3. Speculative decode loop.
    var totalRounds = 0
    var totalProposed = 0
    var totalAccepted = 0
    var ngramRounds = 0
    var mtpRounds = 0

    while generatedTokens.count < maxTokens {
        let remaining = maxTokens - generatedTokens.count
        var ngramDrafts: [Int32] = []
        var mtpDraftArrs: [MLXArray] = []
        var mtpDraftProbRows: [MLXArray] = []
        var mtpTentativeCount = 0

        // 3a. Try zero-cost N-gram prompt lookup first.
        if ngramMaxDraft > 0 && remaining >= 2 {
            let proposed = ngram.propose(maxDraft: min(ngramMaxDraft, remaining - 1))
            if !proposed.isEmpty {
                ngramDrafts = proposed
                ngramRounds += 1
            }
        }

        // 3b. Fall back to native Qwen4 MTP drafter — 100% lazy on GPU, ZERO intermediate eval()!
        if ngramDrafts.isEmpty, useMTP, let mtp = model.mtp, let mCache = mtpCache, remaining >= 2 {
            let k = min(fixedMTPDraft ?? adaptiveK, remaining - 1)
            if !pendingMTPTokens.isEmpty {
                let pendIds = MLXArray(pendingMTPTokens).reshaped([1, pendingMTPTokens.count])
                let pendHyp = pendingMTPHypers.count == 1
                    ? pendingMTPHypers[0]
                    : concatenated(pendingMTPHypers, axis: 1)
                let (mixed, hyper) = mtp(
                    hiddenStates: pendHyp, nextTokenIds: pendIds,
                    embedTokens: model.embedTokens, cache: mCache)
                let logits = model.projectLogits(mixed[0..., (-1)..., 0...])[0, 0, 0...]
                if temperature <= 0 {
                    mtpSeedTokenArr = argMax(logits, axis: -1).asType(.int32).reshaped([1, 1])
                    mtpSeedProbs = nil
                } else {
                    let p = filteredProbs(logits, temperature: temperature, topP: topP)
                    mtpSeedTokenArr = categorical(log(maximum(p, MLXArray(Float(1e-12))))).asType(.int32).reshaped([1, 1])
                    mtpSeedProbs = p.reshaped([1, -1])
                }
                mtpSeedHyper = hyper[0..., (-1)..., 0...]
                pendingMTPTokens.removeAll(keepingCapacity: true)
                pendingMTPHypers.removeAll(keepingCapacity: true)
            }

            if let firstDraftArr = mtpSeedTokenArr, var curHyper = mtpSeedHyper {
                mtpDraftArrs.append(firstDraftArr)
                if let p0 = mtpSeedProbs { mtpDraftProbRows.append(p0) }
                var curTokArr = firstDraftArr
                for _ in 1 ..< k {
                    let (mixed, hyper) = mtp(
                        hiddenStates: curHyper, nextTokenIds: curTokArr,
                        embedTokens: model.embedTokens, cache: mCache)
                    let logits = model.projectLogits(mixed)[0, 0, 0...]
                    if temperature <= 0 {
                        curTokArr = argMax(logits, axis: -1).asType(.int32).reshaped([1, 1])
                    } else {
                        let p = filteredProbs(logits, temperature: temperature, topP: topP)
                        curTokArr = categorical(log(maximum(p, MLXArray(Float(1e-12))))).asType(.int32).reshaped([1, 1])
                        mtpDraftProbRows.append(p.reshaped([1, -1]))
                    }
                    curHyper = hyper
                    mtpDraftArrs.append(curTokArr)
                    mtpTentativeCount += 1
                }
                mtpRounds += 1
            }
        }

        // 3c. Single-token fallback if no drafts available.
        if ngramDrafts.isEmpty && mtpDraftArrs.isEmpty {
            if useMTP {
                let (logits, hyper) = model.forwardWithHyper(bonusTokenArr, cache: cache, checkpoints: nil)
                let nextTok = sampleLogits(logits[0, 0, 0...], temperature: temperature, topP: topP)
                eval(hyper)
                pendingMTPTokens.append(nextTok)
                pendingMTPHypers.append(hyper)
                lastBoundaryHyper = hyper
                bonusToken = nextTok
                bonusTokenArr = MLXArray([nextTok]).reshaped([1, 1])
            } else {
                let logits = model(bonusTokenArr, cache: cache)
                bonusToken = sampleLogits(logits[0, 0, 0...], temperature: temperature, topP: topP)
                bonusTokenArr = MLXArray([bonusToken]).reshaped([1, 1])
            }
            ngram.append(bonusToken)
            if await emitTokens([bonusToken]) { break }
            continue
        }

        // 3d. Target verify pass on [bonusToken, d_1, ..., d_K] with ONE single eval() per round!
        let numDrafts = ngramDrafts.isEmpty ? mtpDraftArrs.count : ngramDrafts.count
        let verifyIds: MLXArray
        if !ngramDrafts.isEmpty {
            var verifyVec: [Int32] = [bonusToken]
            verifyVec.append(contentsOf: ngramDrafts)
            verifyIds = MLXArray(verifyVec).reshaped([1, verifyVec.count])
        } else {
            verifyIds = concatenated([bonusTokenArr] + mtpDraftArrs, axis: 1)
        }

        totalRounds += 1
        totalProposed += numDrafts
        let cp = Qwen4MoESpeculativeCheckpoints()
        let (verifyLogits, verifyHyper) = model.forwardWithHyper(
            verifyIds, cache: cache, checkpoints: cp)

        let accepted: Int
        let nextBonus: Int32
        var emittedThisRound: [Int32] = []
        if temperature <= 0 {
            let targetPreds = argMax(verifyLogits[0], axis: -1).asType(.int32)
            let drafts: [Int32]
            let preds: [Int32]
            if !ngramDrafts.isEmpty {
                eval(targetPreds, verifyHyper)
                drafts = ngramDrafts
                preds = targetPreds.asArray(Int32.self)
            } else {
                let draftFlat = concatenated(mtpDraftArrs, axis: 1).squeezed(axis: 0)
                let combined = concatenated([draftFlat, targetPreds])
                eval(combined, verifyHyper)
                let vals = combined.asArray(Int32.self)
                drafts = Array(vals[0 ..< numDrafts])
                preds = Array(vals[numDrafts ..< (2 * numDrafts + 1)])
            }
            var acc = 0
            while acc < numDrafts && preds[acc] == drafts[acc] {
                emittedThisRound.append(drafts[acc])
                acc += 1
            }
            accepted = acc
            nextBonus = preds[acc]
            emittedThisRound.append(nextBonus)
        } else if !ngramDrafts.isEmpty {
            // Single-eval vectorized target sampling for N-gram drafts at temp > 0.
            let pTarget = filteredProbs(verifyLogits[0], temperature: temperature, topP: topP)
            let targetSampled = categorical(log(maximum(pTarget, MLXArray(Float(1e-12))))).asType(.int32)
            eval(targetSampled, verifyHyper)
            let preds = targetSampled.asArray(Int32.self)
            var acc = 0
            while acc < numDrafts && preds[acc] == ngramDrafts[acc] {
                emittedThisRound.append(ngramDrafts[acc])
                acc += 1
            }
            accepted = acc
            nextBonus = preds[acc]
            emittedThisRound.append(nextBonus)
        } else {
            // Single-eval exact Leviathan/Chen speculative rejection sampling on GPU (temp > 0).
            let draftFlat = concatenated(mtpDraftArrs, axis: 1).squeezed(axis: 0)
            let pDraftAll = concatenated(mtpDraftProbRows, axis: 0)
            let pTarget = filteredProbs(verifyLogits[0], temperature: temperature, topP: topP)
            let pTargetPrefix = pTarget[0 ..< numDrafts]
            let idxCol = draftFlat[0..., .newAxis]
            let pTAtDraft = takeAlong(pTargetPrefix, idxCol, axis: -1).squeezed(axis: -1)
            let pDAtDraft = takeAlong(pDraftAll, idxCol, axis: -1).squeezed(axis: -1)
            let ratio = minimum(pTAtDraft / maximum(pDAtDraft, MLXArray(Float(1e-12))), MLXArray(Float(1.0)))
            let u = MLXRandom.uniform(low: 0.0, high: 1.0, [numDrafts])
            let acceptMask = u .< ratio

            let residual = maximum(pTargetPrefix - pDraftAll, MLXArray(Float(0)))
            let resSum = residual.sum(axis: -1, keepDims: true)
            let safeRes = MLX.where(resSum .> MLXArray(Float(1e-8)), residual / maximum(resSum, MLXArray(Float(1e-8))), pTargetPrefix)
            let corrToks = categorical(log(maximum(safeRes, MLXArray(Float(1e-12))))).asType(.int32)
            let bonusTok = categorical(log(maximum(pTarget[numDrafts], MLXArray(Float(1e-12))))).asType(.int32)

            eval(draftFlat, acceptMask, corrToks, bonusTok, verifyHyper)
            let drafts = draftFlat.asArray(Int32.self)
            let maskVals = acceptMask.asArray(Bool.self)
            let corrs = corrToks.asArray(Int32.self)
            var acc = 0
            while acc < numDrafts && maskVals[acc] {
                emittedThisRound.append(drafts[acc])
                acc += 1
            }
            accepted = acc
            nextBonus = acc < numDrafts ? corrs[acc] : bonusTok.item(Int32.self)
            emittedThisRound.append(nextBonus)
        }

        totalAccepted += accepted
        if fixedMTPDraft == nil && ngramDrafts.isEmpty && numDrafts > 0 {
            if accepted == numDrafts {
                fullAcceptStreak += 1
                zeroAcceptStreak = 0
                if fullAcceptStreak >= 2 && adaptiveK < 5 {
                    adaptiveK += 1
                    fullAcceptStreak = 0
                }
            } else if accepted == 0 {
                zeroAcceptStreak += 1
                fullAcceptStreak = 0
                if zeroAcceptStreak >= 2 && adaptiveK > 2 {
                    adaptiveK -= 1
                    zeroAcceptStreak = 0
                }
            } else {
                fullAcceptStreak = 0
                zeroAcceptStreak = 0
            }
        }
        cp.rollback(cache: cache, keepCount: accepted + 1, totalCount: numDrafts + 1)
        lastBoundaryHyper = verifyHyper[0..., accepted ..< (accepted + 1), 0...]

        if let mCache = mtpCache {
            if mtpTentativeCount > 0 {
                _ = mCache[0].trim(mtpTentativeCount)
            }
            pendingMTPTokens.append(contentsOf: emittedThisRound)
            pendingMTPHypers.append(verifyHyper[0..., 0 ..< (accepted + 1), 0...])
            mtpSeedTokenArr = nil
            mtpSeedProbs = nil
            mtpSeedHyper = nil
        }

        bonusToken = nextBonus
        bonusTokenArr = MLXArray([nextBonus]).reshaped([1, 1])
        ngram.append(contentsOf: emittedThisRound)
        if await emitTokens(emittedThisRound) { break }
    }

    await finishToolProcessor()

    // Prepare clean MTP continuation for multi-turn reuse: align mCache to end at (activeCache.offset - 1)
    // so next turn's suffix pairs [boundaryHyper, suffixHyper] with [suffixTokens, firstBonus].
    var nextContinuation: Qwen4MTPContinuation? = nil
    if useMTP, let mtp = model.mtp, let mCache = mtpCache, let boundary = lastBoundaryHyper {
        if pendingMTPTokens.count > 1 {
            // Feed all pending pairs EXCEPT the final un-committed bonusToken so mCache ends at (activeCache.offset - 1).
            let commitCount = pendingMTPTokens.count - 1
            let pendIds = MLXArray(Array(pendingMTPTokens.prefix(commitCount))).reshaped([1, commitCount])
            let allPendHyp = pendingMTPHypers.count == 1
                ? pendingMTPHypers[0]
                : concatenated(pendingMTPHypers, axis: 1)
            let pendHyp = allPendHyp[0..., 0 ..< commitCount, 0...]
            let _ = mtp(
                hiddenStates: pendHyp, nextTokenIds: pendIds,
                embedTokens: model.embedTokens, cache: mCache)
        }
        eval(boundary)
        nextContinuation = Qwen4MTPContinuation(cache: mCache, boundaryHyper: boundary)
    }

    let decodeDuration = ContinuousClock.now - tDecodeStart
    let decodeSec = Double(decodeDuration.components.seconds)
        + Double(decodeDuration.components.attoseconds) * 1e-18
    let decodeTPS = decodeSec > 0 ? Double(max(0, generatedTokens.count - 1)) / decodeSec : 0
    let accRate = totalProposed > 0 ? (100.0 * Double(totalAccepted) / Double(totalProposed)) : 0.0
    fputs(
        String(
            format: "Qwen4Spec: rounds=%d proposed=%d accepted=%d (%.1f%%) ngram=%d mtp=%d decode=%.1f tok/s\n",
            totalRounds, totalProposed, totalAccepted, accRate, ngramRounds, mtpRounds, decodeTPS),
        stderr
    )

    let allTokens = cachedPrefixTokens + promptVec + generatedTokens
    return (
        MLXEngine.GenerationStats(
            text: fullText,
            toolCalls: capturedCalls,
            promptTokens: totalPromptTokens,
            cachedTokens: cachedTokens,
            predictedTokens: generatedTokens.count,
            promptTokPerSec: promptTPS,
            decodeTokPerSec: decodeTPS,
            reachedLimit: generatedTokens.count >= maxTokens, mtpEnabled: useMTP
        ),
        allTokens,
        nextContinuation
    )
}
