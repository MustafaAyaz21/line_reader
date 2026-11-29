import json
import os
import re
import sys

os.environ["TQDM_DISABLE"] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"

import numpy as np
from scipy import signal
import soundfile as sf
import torch


ABBREVS = {
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st",
    "vs", "etc", "e.g", "i.e", "u.s", "u.k",
}


def split_content_sentences(content):
    """Flutter ArticleTextParser ve server.ps1 ile birebir aynı paragraf/cümle bölme."""
    norm = str(content or "").replace("\r\n", "\n").strip()
    if not norm:
        return []

    if "\n\n" in norm:
        raw_paras = re.split(r"\n\s*\n+", norm)
    else:
        raw_paras = norm.split("\n")
    paragraphs = [p.strip() for p in raw_paras if p.strip()]

    sentences = []
    for p_idx, para in enumerate(paragraphs):
        seg_start = 0
        local_s = 0
        i = 0
        n = len(para)
        while i < n:
            ch = para[i]
            if ch in ".!?":
                skip_dot = False
                if ch == ".":
                    if i > 0 and i + 1 < n and para[i - 1].isdigit() and para[i + 1].isdigit():
                        skip_dot = True
                    else:
                        tok_start = i - 1
                        while tok_start >= 0 and not para[tok_start].isspace() and para[tok_start] not in '("\'':
                            tok_start -= 1
                        tok = para[tok_start + 1 : i].lower()
                        if tok in ABBREVS or (len(tok) == 1 and tok.isalpha()):
                            skip_dot = True
                if skip_dot:
                    i += 1
                    continue

                end = i + 1
                while end < n and para[end] in '.!?"\')\u201D\u2019':
                    end += 1
                if end >= n or para[end].isspace():
                    piece = para[seg_start:end].strip()
                    if piece:
                        sentences.append({"p": p_idx, "s": local_s, "text": piece})
                        local_s += 1
                    seg_start = end
                    i = end
                    continue
            i += 1
        if seg_start < n:
            piece = para[seg_start:].strip()
            if piece:
                sentences.append({"p": p_idx, "s": local_s, "text": piece})
    return sentences


def norm_word(w):
    return re.sub(r"[^a-z0-9]", "", str(w or "").lower())


def words_match(a, b):
    if not a or not b:
        return False
    if a == b:
        return True
    if len(a) >= 4 and len(b) >= 4 and (a.startswith(b[:4]) or b.startswith(a[:4])):
        return True
    return False


def transcribe_words(wav_path):
    """Önbellekteki Whisper Large-v3-Turbo ile kelime bazlı zaman damgaları çıkarır."""
    from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor, pipeline

    audio, sr = sf.read(wav_path, dtype="float32")
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    total_ms = int(round((len(audio) * 1000.0) / float(sr)))

    if sr != 16000:
        num_samples = int(round(len(audio) * 16000.0 / float(sr)))
        audio = signal.resample(audio, num_samples).astype(np.float32)
        sr = 16000

    device = "cuda" if torch.cuda.is_available() else "cpu"
    torch_dtype = torch.float16 if device == "cuda" else torch.float32
    model_id = "openai/whisper-large-v3-turbo"

    try:
        model = AutoModelForSpeechSeq2Seq.from_pretrained(
            model_id, torch_dtype=torch_dtype, low_cpu_mem_usage=True, local_files_only=True
        )
        processor = AutoProcessor.from_pretrained(model_id, local_files_only=True)
    except Exception:
        model = AutoModelForSpeechSeq2Seq.from_pretrained(
            model_id, torch_dtype=torch_dtype, low_cpu_mem_usage=True
        )
        processor = AutoProcessor.from_pretrained(model_id)

    model.to(device)

    asr = pipeline(
        "automatic-speech-recognition",
        model=model,
        tokenizer=processor.tokenizer,
        feature_extractor=processor.feature_extractor,
        torch_dtype=torch_dtype,
        device=0 if device == "cuda" else -1,
        chunk_length_s=30,
        stride_length_s=5,
    )

    out = asr(
        {"raw": audio, "sampling_rate": sr},
        return_timestamps="word",
        generate_kwargs={"language": "english", "task": "transcribe"},
    )

    raw_chunks = out.get("chunks") or []
    words = []
    for ch in raw_chunks:
        ts = ch.get("timestamp")
        if not ts or ts[0] is None:
            continue
        start_ms = max(0, int(round(float(ts[0]) * 1000.0)))
        end_ms = int(round(float(ts[1]) * 1000.0)) if ts[1] is not None else (start_ms + 250)
        if end_ms <= start_ms:
            end_ms = start_ms + 120
        txt = norm_word(ch.get("text", ""))
        if txt:
            words.append({"w": txt, "start_ms": start_ms, "end_ms": end_ms})

    return words, total_ms, device


def align_sentences_to_words(sentences, words, total_ms):
    """Monotonik kayan pencere ile her cümlenin gerçek başlangıç/bitiş milisaniyesini bulur."""
    n_sent = len(sentences)
    if n_sent == 0:
        return []
    if not words:
        return []

    sent_tokens = []
    for s in sentences:
        toks = [norm_word(t) for t in re.findall(r"[A-Za-z0-9']+", s["text"])]
        toks = [t for t in toks if t]
        sent_tokens.append(toks)

    n_words = len(words)
    matched_starts = [None] * n_sent
    matched_ends = [None] * n_sent

    cursor = 0
    for idx, toks in enumerate(sent_tokens):
        if not toks or cursor >= n_words:
            continue

        # Cümlenin ilk 2-3 kelimesini ileriye dönük pencerede ara
        head = toks[:3]
        search_limit = min(n_words, cursor + max(25, len(toks) * 2))
        best_pos = -1
        best_score = 0

        for pos in range(cursor, search_limit):
            score = 0
            for k, hw in enumerate(head):
                if pos + k < n_words and words_match(words[pos + k]["w"], hw):
                    score += 2 if k == 0 else 1
            if score > best_score:
                best_score = score
                best_pos = pos
                if score >= (2 + max(0, len(head) - 1)):
                    break

        if best_pos >= 0 and best_score >= 2:
            matched_starts[idx] = words[best_pos]["start_ms"]
            # Cümlenin son kelimesini beklenen uzunluk civarında ara
            est_end = min(n_words - 1, best_pos + max(0, len(toks) - 1))
            tail_w = toks[-1]
            win_lo = max(best_pos, est_end - 6)
            win_hi = min(n_words - 1, est_end + 8)
            end_pos = est_end
            for ep in range(win_lo, win_hi + 1):
                if words_match(words[ep]["w"], tail_w):
                    end_pos = ep
                    break
            matched_ends[idx] = words[end_pos]["end_ms"]
            cursor = min(n_words - 1, end_pos + 1)

    # Eşleşemeyen nadir cümleleri komşularından orantılı doldur
    for i in range(n_sent):
        if matched_starts[i] is None:
            prev_ms = 0
            for j in range(i - 1, -1, -1):
                if matched_ends[j] is not None:
                    prev_ms = matched_ends[j]
                    break
            next_ms = total_ms
            next_idx = n_sent
            for j in range(i + 1, n_sent):
                if matched_starts[j] is not None:
                    next_ms = matched_starts[j]
                    next_idx = j
                    break
            span_count = max(1, next_idx - i)
            step = max(250, int(round((next_ms - prev_ms) / span_count)))
            matched_starts[i] = prev_ms
            matched_ends[i] = min(total_ms, prev_ms + step)

    # Sınırları temizle: üst üste binme ve boşlukları yumuşat
    segments = []
    for i, s in enumerate(sentences):
        st = int(matched_starts[i])
        if i == 0:
            st = min(st, 250) if st < 800 else st
        if i + 1 < n_sent:
            next_st = int(matched_starts[i + 1])
            en = next_st if next_st > st + 120 else max(st + 200, int(matched_ends[i] or (st + 300)))
        else:
            en = max(total_ms, int(matched_ends[i] or total_ms))
        if en <= st:
            en = st + 200
        segments.append({
            "p": int(s["p"]),
            "s": int(s["s"]),
            "start_ms": st,
            "end_ms": en,
        })

    return segments


def main():
    if len(sys.argv) < 4:
        print("Usage: python whisper_align.py <audio.wav> <content.txt> <out.json>", file=sys.stderr)
        sys.exit(1)

    wav_path = sys.argv[1]
    content_path = sys.argv[2]
    out_path = sys.argv[3]

    with open(content_path, "r", encoding="utf-8-sig") as f:
        content = f.read()

    sentences = split_content_sentences(content)
    words, total_ms, device = transcribe_words(wav_path)
    segments = align_sentences_to_words(sentences, words, total_ms)

    result = {
        "ok": True,
        "device": device,
        "duration_ms": total_ms,
        "word_count": len(words),
        "segments": segments,
    }
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False)

    print(json.dumps({"ok": True, "device": device, "duration_ms": total_ms, "segments": len(segments)}))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
