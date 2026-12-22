#!/usr/bin/env python3
"""
High-quality multilingual (RU / EN / mixed RU+EN) disfluency & self-correction dataset generator
for fine-tuning microsoft/mdeberta-v3-base (Token Classification: 0=KEEP, 1=DELETE).

Features:
- Language mix: ~55% Russian, ~20% English, ~25% mixed RU+EN in varied proportions.
- Varied lengths: ultra-short (3-8 words), short (9-25), medium (26-80), long (80-240+ words).
- Pause token `[P]` inserted where natural dictation pauses occur (matches TinyASR timestamps).
- Realistic disfluencies:
  1) Filler words / parasites (RU & EN)
  2) Immediate stutters & post-pause repeats
  3) Self-corrections with repair markers ("нет,", "ой,", "точнее,", "I mean,", "actually,")
  4) ASR misrecognition followed by `[P]` and user repeating the intended word
  5) Hard negatives: clean sentences + meaningful uses of filler-like words + intentional repeats
"""

import argparse
import json
import os
import random
from dataclasses import dataclass
from typing import List, Tuple

PAUSE = "[P]"

# ---------------------------------------------------------------------------
# Diverse sentence building blocks (RU, EN, Mixed RU+EN)
# ---------------------------------------------------------------------------

RU_SUBJECTS_BY_FORM = [
    ("Я", "m"), ("Алексей", "m"), ("Дмитрий", "m"), ("Дизайнер", "m"),
    ("Разработчик", "m"), ("Клиент", "m"), ("Менеджер", "m"), ("Заказчик", "m"),
    ("Тестировщик", "m"), ("Наш отдел", "m"), ("Новый стажёр", "m"), ("Техлид", "m"),
    ("Руководитель проекта", "m"),
    ("Мария", "f"), ("Анна", "f"), ("Команда", "f"),
    ("Мы", "p"), ("Коллеги", "p"),
]

RU_VERBS_ACTIONS = [
    ("проверил", "проверила", "проверили", "отчёт за прошлый квартал"),
    ("подготовил", "подготовила", "подготовили", "презентацию для встречи"),
    ("обновил", "обновила", "обновили", "макеты на главной странице"),
    ("согласовал", "согласовала", "согласовали", "бюджет на следующий месяц"),
    ("отправил", "отправила", "отправили", "документы на подпись юристам"),
    ("исправил", "исправила", "исправили", "ошибку в модуле авторизации"),
    ("настроил", "настроила", "настроили", "уведомления в мобильном приложении"),
    ("добавил", "добавила", "добавили", "поддержку тёмной темы в настройках"),
    ("собрал", "собрала", "собрали", "обратную связь от первых пользователей"),
    ("перенёс", "перенесла", "перенесли", "базу данных на новый сервер"),
    ("оптимизировал", "оптимизировала", "оптимизировали", "загрузку изображений на старте"),
    ("написал", "написала", "написали", "подробную инструкцию по установке"),
    ("записал", "записала", "записали", "короткое видео с демонстрацией"),
    ("проанализировал", "проанализировала", "проанализировали", "статистику за последнюю неделю"),
    ("закрыл", "закрыла", "закрыли", "все критичные задачи из списка"),
    ("обсудил", "обсудила", "обсудили", "архитектуру нового сервиса с командой"),
    ("проверил", "проверила", "проверили", "работу микрофона на ноутбуке"),
    ("подключил", "подключила", "подключили", "локальную модель распознавания речи"),
    ("улучшил", "улучшила", "улучшили", "плавность анимации в интерфейсе"),
    ("заказал", "заказала", "заказали", "доставку оборудования в офис"),
]

RU_TIME_PLACE = [
    "сегодня утром", "вчера вечером", "до конца недели", "в понедельник в десять",
    "после обеда", "на следующем созвоне", "перед релизом", "в ближайшие два дня",
    "к пятнице", "прямо сейчас", "через полчаса", "на следующей неделе",
    "в начале месяца", "сразу после тестирования",
]

RU_CONNECTORS = [
    "потому что", "поэтому", "при этом", "кроме того,", "а затем", "но при этом",
    "чтобы потом", "и ещё важно, что", "однако", "в результате", "после чего",
]

RU_CLAUSES = [
    "нам нужно успеть всё проверить до запуска",
    "пользователи давно просили добавить эту функцию",
    "без этого обновление не пройдёт ревью",
    "сейчас интерфейс работает заметно быстрее",
    "нужно отдельно протестировать версию для Windows",
    "надо убедиться, что фокус окна не теряется",
    "текст должен вставляться ровно в позицию курсора",
    "качество распознавания сильно выросло на длинных фразах",
    "лучше не нагружать процессор лишними вычислениями",
    "важно сохранить оригинальный стиль речи без перефразирования",
    "модель должна работать полностью локально без интернета",
    "мы сможем выпустить первую публичную версию уже скоро",
    "осталось поправить пару мелких деталей в вёрстке",
    "надо обязательно проверить права доступа в системе",
    "если появятся баги, мы сразу их поправим",
    "всё выглядит очень аккуратно и прозрачно",
]

RU_SHORT_PHRASES = [
    "Привет, как твои дела?",
    "Отправь мне ссылку на документ.",
    "Давай созвонимся через пятнадцать минут.",
    "Проверь, пожалуйста, новую сборку.",
    "Всё работает отлично, спасибо!",
    "Я уже выехал, буду через полчаса.",
    "Купи по дороге молоко и хлеб.",
    "Запиши эту идею в заметки.",
    "Перенеси встречу на завтра на одиннадцать.",
    "Открой настройки и проверь микрофон.",
    "Сколько времени займёт эта задача?",
    "Нам нужно обсудить детали договора.",
    "Подтверди, пожалуйста, получение письма.",
    "Закрой старую вкладку и обнови страницу.",
]

EN_SUBJECTS = [
    "I", "We", "The team", "Our designer", "The engineer", "The client",
    "Sarah", "Michael", "Alex", "David", "Product lead", "QA",
]

EN_VERBS_ACTIONS = [
    "reviewed the pull request before merging",
    "updated the glass overlay rendering pipeline",
    "fixed the focus issue on Windows eleven",
    "tested the speech recognition latency on CPU",
    "prepared the release notes for version one",
    "uploaded the quantized model weights to storage",
    "refactored the audio resampling buffer",
    "scheduled a quick sync with the frontend team",
    "verified the keyboard shortcut behavior across apps",
    "cleaned up the temporary cache files",
    "benchmarked the inference speed on Apple Silicon",
    "wrote unit tests for the chunking logic",
    "improved the neon gradient animation smoothness",
    "checked the license compatibility for commercial use",
]

EN_TIME_PLACE = [
    "this morning", "yesterday afternoon", "before the release", "by Friday",
    "in twenty minutes", "right after lunch", "next Monday", "later today",
    "during the demo", "before the end of the sprint",
]

EN_CONNECTORS = [
    "because", "so that", "and then", "however,", "meanwhile,", "which means",
    "after that,", "also,", "although",
]

EN_CLAUSES = [
    "we want zero noticeable lag during live dictation",
    "the overlay should stay completely transparent above the cursor",
    "long paragraphs must be processed in overlapping chunks",
    "users expect accurate punctuation and clean text",
    "the app runs fully offline without sending audio anywhere",
    "we should keep the memory footprint as small as possible",
    "the build script downloads models automatically on first setup",
    "everything compiles cleanly on both macOS and Windows",
]

EN_SHORT_PHRASES = [
    "Hey, can you check this link?",
    "Let's meet tomorrow at ten.",
    "Please send me the updated file.",
    "Everything works smoothly now, thanks!",
    "Where should we put the model weights?",
    "I'll finish this task in ten minutes.",
    "Can we reschedule our call to Thursday?",
    "Make sure the microphone permission is enabled.",
]

# Mixed RU+EN templates (varied ratios: mostly RU + EN terms, 50/50, EN + RU)
MIXED_TEMPLATES = [
    "Надо пофиксить bug в pull request перед тем, как делать release.",
    "Скинь мне feedback по design system до конца дня.",
    "Я обновил pipeline для fine-tuning модели и проверил metrics на validation set.",
    "Давай сделаем quick sync в Zoom и обсудим roadmap на следующий quarter.",
    "Мы перевели inference на ONNX Runtime, чтобы получить низкий latency на Windows.",
    "Проверь, пожалуйста, как работает overlay в Chrome, VS Code и Slack.",
    "Нужно добавить chunking с overlap, иначе длинный transcript обрежется по max length.",
    "Запушил новый commit в main branch, можно запускать build script.",
    "Let's check the benchmark results, а потом решим, какую модель брать в продакшн.",
    "We need to test the keyboard hook, потому что на некоторых ноутбуках F8 работает как media key.",
    "Please review my PR today, там буквально пару строк в конфиге поменял.",
    "После quantization в INT8 размер модели упал в четыре раза, and the accuracy stayed almost identical.",
    "Если использовать MIT или Apache license, можно спокойно выпускать closed-source коммерческий продукт.",
    "В Direct2D и DirectWrite текст рендерится очень плавно, especially with ClearType and hardware acceleration.",
    "Сделай backup базы перед migration, just in case something goes wrong.",
    "У нас сейчас отличный precision, но надо ещё чуть подтянуть recall на сложных self-corrections.",
    "I'll send you the installer script, просто запусти его в PowerShell от обычного пользователя.",
    "Дизайн в стиле Liquid Glass смотрится супер чисто, especially over dark mode apps.",
    "Нужно проверить, чтобы token classification не удалял важные слова в edge cases.",
    "Давай задеплоим staging build сегодня вечером, and tomorrow we'll do a full QA pass.",
]

# ---------------------------------------------------------------------------
# Fillers, self-corrections, ASR misrecognition pairs, and hard negatives
# ---------------------------------------------------------------------------

RU_FILLERS = [
    ["ну"], ["типа"], ["короче"], ["эээ"], ["эм"], ["ммм"],
    ["как", "бы"], ["вот"], ["в", "общем"], ["значит"], ["собственно"],
    ["ну", "типа"], ["эм", "ну"], ["короче", "говоря"], ["так", "сказать"],
]

EN_FILLERS = [
    ["uh"], ["um"], ["erm"], ["like"], ["you", "know"], ["basically"],
    ["actually"], ["I", "mean"], ["sort", "of"], ["kind", "of"], ["uh", "like"],
]

RU_CORRECTIONS: List[Tuple[List[str], List[str], List[str]]] = [
    (["в", "среду"], ["нет,"], ["в", "четверг"]),
    (["в", "понедельник"], ["ой,"], ["во", "вторник"]),
    (["в", "пять", "часов"], ["точнее,"], ["в", "шесть", "часов"]),
    (["Алексею"], ["ой,", "нет,"], ["Дмитрию"]),
    (["удалить"], ["вернее,"], ["архивировать"]),
    (["три", "тысячи"], ["то", "есть"], ["четыре", "тысячи"]),
    (["завтра", "утром"], ["нет,", "давай"], ["послезавтра", "утром"]),
    (["на", "первой", "странице"], ["точнее,"], ["на", "второй", "странице"]),
    (["красную", "кнопку"], ["ой,"], ["фиолетовую", "кнопку"]),
    (["десять", "минут"], ["вернее,"], ["двадцать", "минут"]),
    (["в", "телеграм"], ["нет,"], ["на", "почту"]),
    (["на", "сервере"], ["то", "есть"], ["локально"]),
]

EN_CORRECTIONS: List[Tuple[List[str], List[str], List[str]]] = [
    (["on", "Tuesday"], ["no,"], ["on", "Wednesday"]),
    (["to", "Alex"], ["I", "mean,"], ["to", "David"]),
    (["twenty", "minutes"], ["actually,"], ["thirty", "minutes"]),
    (["delete"], ["sorry,"], ["archive"]),
    (["five", "dollars"], ["no,", "wait,"], ["fifteen", "dollars"]),
    (["in", "Chrome"], ["I", "mean,"], ["in", "Safari"]),
    (["tomorrow"], ["actually,"], ["next", "week"]),
    (["three", "hundred"], ["or", "rather,"], ["four", "hundred"]),
]

# (wrong ASR word, intended word) — simulates ASR misrecognition + user repeating the intended word
ASR_CONFUSION_PAIRS: List[Tuple[str, str]] = [
    ("приведи", "переведи"),
    ("корова", "коробка"),
    ("компиляция", "публикация"),
    ("деплой", "диплом"),
    ("компания", "кампания"),
    ("презентация", "превентация"),
    ("контакт", "контракт"),
    ("проект", "проспект"),
    ("модуль", "модель"),
    ("файлик", "файл"),
    ("курса", "курсора"),
    ("окна", "окно"),
    ("вставка", "выставка"),
    ("server", "service"),
    ("weather", "whether"),
    ("check", "chat"),
    ("model", "module"),
    ("glass", "class"),
    ("track", "tract"),
    ("build", "bill"),
    ("merge", "march"),
]

# Hard negatives: filler-like words or intentional repeats that MUST be KEPT (all labels = 0)
HARD_NEGATIVES = [
    "I really like this liquid glass design.",
    "It looks like a native macOS feature.",
    "We need to be kind of careful with edge cases, no, actually it is very important.",
    "Actually, the benchmark results are better than expected.",
    "You know the password for the test server, right?",
    "This is a new kind of neural network architecture.",
    "I mean what I said during the meeting.",
    "Step by step we will finish the entire release.",
    "Please test it again and again until there are no bugs.",
    "Ну и отлично, тогда так и сделаем!",
    "Это очень, очень важное обновление для всех пользователей.",
    "Он работает типа архитектора в крупной компании.",
    "Мы шли всё дальше и дальше по списку задач.",
    "Вот именно этот файл нужно отправить клиенту.",
    "Короче говоря, путь оказался короче, чем мы думали.",
    "Значит ли это, что модель работает полностью офлайн?",
    "Нет, нет, не удаляй этот документ, он мне нужен!",
    "Да, да, я тебя отлично слышу.",
    "Она как бы намекнула, что сроки перенесли.",
    "I like working with Rust, потому что код работает очень быстро.",
    "Вот этот pull request реально like a breath of fresh air.",
]


def tokenize_words(text: str) -> List[str]:
    return [w for w in text.strip().split() if w]


def build_clean_sentence(rng: random.Random, lang: str) -> List[str]:
    if lang == "ru":
        r = rng.random()
        if r < 0.25:
            return tokenize_words(rng.choice(RU_SHORT_PHRASES))
        s, form = rng.choice(RU_SUBJECTS_BY_FORM)
        vm, vf, vp, obj = rng.choice(RU_VERBS_ACTIONS)
        verb = vm if form == "m" else (vf if form == "f" else vp)
        v = f"{verb} {obj}"
        t = rng.choice(RU_TIME_PLACE)
        if r < 0.62:
            return tokenize_words(f"{s} {t} {v}.")
        conn = rng.choice(RU_CONNECTORS)
        clause = rng.choice(RU_CLAUSES)
        return tokenize_words(f"{s} {t} {v}, {conn} {clause}.")
    elif lang == "en":
        r = rng.random()
        if r < 0.25:
            return tokenize_words(rng.choice(EN_SHORT_PHRASES))
        s = rng.choice(EN_SUBJECTS)
        v = rng.choice(EN_VERBS_ACTIONS)
        t = rng.choice(EN_TIME_PLACE)
        if r < 0.62:
            return tokenize_words(f"{s} {v} {t}.")
        conn = rng.choice(EN_CONNECTORS)
        clause = rng.choice(EN_CLAUSES)
        return tokenize_words(f"{s} {v} {t}, {conn} {clause}.")
    else:
        # Mixed RU+EN in varied proportions
        r = rng.random()
        if r < 0.60:
            return tokenize_words(rng.choice(MIXED_TEMPLATES))
        elif r < 0.80:
            # Combine a Russian sentence and an English sentence
            return build_clean_sentence(rng, "ru") + build_clean_sentence(rng, "en")
        else:
            # Combine an English sentence and a Russian sentence
            return build_clean_sentence(rng, "en") + build_clean_sentence(rng, "ru")


def build_multi_sentence(rng: random.Random, lang: str, bucket: str) -> List[str]:
    if bucket == "ultra_short":
        if lang == "ru":
            return tokenize_words(rng.choice(RU_SHORT_PHRASES))
        elif lang == "en":
            return tokenize_words(rng.choice(EN_SHORT_PHRASES))
        else:
            return tokenize_words(rng.choice(MIXED_TEMPLATES))

    if bucket == "short":
        n_sent = 1
    elif bucket == "medium":
        n_sent = rng.randint(2, 4)
    else:  # long (80-240+ words, exercises overlapping chunks)
        n_sent = rng.randint(6, 14)

    words: List[str] = []
    for _ in range(n_sent):
        if lang == "mixed":
            sub_lang = rng.choices(["mixed", "ru", "en"], weights=[0.45, 0.35, 0.20])[0]
        else:
            sub_lang = lang
        words.extend(build_clean_sentence(rng, sub_lang))
    return words


def is_cyrillic_word(w: str) -> bool:
    return any("а" <= c.lower() <= "я" or c.lower() == "ё" for c in w)


def corrupt_word_phonetically(rng: random.Random, word: str) -> str:
    """Creates a plausible ASR misrecognition of a word (swap/drop/replace a letter)."""
    clean = word.strip(".,!?;:\"'()[]")
    if len(clean) < 4:
        return word
    chars = list(clean)
    idx = rng.randint(1, len(chars) - 2)
    op = rng.choice(["swap", "drop", "replace"])
    if op == "swap" and idx + 1 < len(chars):
        chars[idx], chars[idx + 1] = chars[idx + 1], chars[idx]
    elif op == "drop":
        chars.pop(idx)
    else:
        if is_cyrillic_word(clean):
            chars[idx] = rng.choice("аеиоупрстклмн")
        else:
            chars[idx] = rng.choice("aeiourstlnmp")
    return "".join(chars)


def inject_disfluencies(
    rng: random.Random,
    clean_words: List[str],
    lang: str,
) -> Tuple[List[str], List[int]]:
    """
    Injects realistic dictation disfluencies into clean_words while tracking exact
    word-level labels: 0 = KEEP, 1 = DELETE.
    Pause markers `[P]` are always labeled 1 (DELETE) so they are removed from final output.
    """
    tokens: List[str] = []
    labels: List[int] = []

    n = len(clean_words)
    # Scale number of disfluency events roughly with length
    target_events = max(1, int(n / rng.uniform(10.0, 22.0)))
    event_positions = set(rng.sample(range(n), k=min(n, target_events)))

    # Occasionally prepend a leading filler ("Ну...", "Эээ...", "Um...")
    if rng.random() < 0.28:
        filler_pool = RU_FILLERS if (lang == "ru" or (lang == "mixed" and rng.random() < 0.7)) else EN_FILLERS
        f = rng.choice(filler_pool)
        tokens.extend(f)
        labels.extend([1] * len(f))
        if rng.random() < 0.45:
            tokens.append(PAUSE)
            labels.append(1)

    i = 0
    while i < n:
        w = clean_words[i]
        if i in event_positions:
            word_is_ru = is_cyrillic_word(w)
            event_type = rng.choices(
                ["filler", "stutter", "pause_repeat", "self_correction", "asr_retry"],
                weights=[0.34, 0.18, 0.20, 0.14, 0.14],
            )[0]

            if event_type == "filler":
                filler = rng.choice(RU_FILLERS if word_is_ru else EN_FILLERS)
                tokens.extend(filler)
                labels.extend([1] * len(filler))
                if rng.random() < 0.35:
                    tokens.append(PAUSE)
                    labels.append(1)
                tokens.append(w)
                labels.append(0)

            elif event_type == "stutter":
                # Immediate repeat of 1 or 2 words ("я я хотел", "мы должны мы должны")
                span = 2 if (i + 1 < n and rng.random() < 0.35) else 1
                chunk = clean_words[i : i + span]
                tokens.extend(chunk)
                labels.extend([1] * len(chunk))
                tokens.extend(chunk)
                labels.extend([0] * len(chunk))
                i += span
                continue

            elif event_type == "pause_repeat":
                # User pauses to catch breath and repeats 1-2 words
                span = 2 if (i + 1 < n and rng.random() < 0.45) else 1
                chunk = clean_words[i : i + span]
                tokens.extend(chunk)
                labels.extend([1] * len(chunk))
                tokens.append(PAUSE)
                labels.append(1)
                if rng.random() < 0.25:
                    f = rng.choice(RU_FILLERS if word_is_ru else EN_FILLERS)
                    tokens.extend(f)
                    labels.extend([1] * len(f))
                tokens.extend(chunk)
                labels.extend([0] * len(chunk))
                i += span
                continue

            elif event_type == "self_correction":
                # Insert a natural self-correction phrase ("в среду, нет, в четверг")
                corr = rng.choice(RU_CORRECTIONS if word_is_ru else EN_CORRECTIONS)
                wrong_part, marker_part, right_part = corr
                tokens.extend(wrong_part)
                labels.extend([1] * len(wrong_part))
                if rng.random() < 0.4:
                    tokens.append(PAUSE)
                    labels.append(1)
                tokens.extend(marker_part)
                labels.extend([1] * len(marker_part))
                tokens.extend(right_part)
                labels.extend([0] * len(right_part))
                tokens.append(w)
                labels.append(0)

            elif event_type == "asr_retry":
                # ASR misrecognized a word, user paused and repeated the intended word
                if rng.random() < 0.35:
                    wrong_w, right_w = rng.choice(
                        [p for p in ASR_CONFUSION_PAIRS if is_cyrillic_word(p[1]) == word_is_ru]
                        or ASR_CONFUSION_PAIRS
                    )
                    tokens.append(wrong_w)
                    labels.append(1)
                    tokens.append(PAUSE)
                    labels.append(1)
                    tokens.append(right_w)
                    labels.append(0)
                    tokens.append(w)
                    labels.append(0)
                else:
                    bad = corrupt_word_phonetically(rng, w)
                    if bad.lower() != w.lower():
                        tokens.append(bad)
                        labels.append(1)
                        tokens.append(PAUSE)
                        labels.append(1)
                    tokens.append(w)
                    labels.append(0)
        else:
            # Occasional natural pause between sentences (still `[P]` -> DELETE, surrounding words KEEP)
            if i > 0 and clean_words[i - 1].endswith((".", "?", "!")) and rng.random() < 0.35:
                tokens.append(PAUSE)
                labels.append(1)
            tokens.append(w)
            labels.append(0)

        i += 1

    # Occasional trailing filler ("...короче", "...ну вот")
    if rng.random() < 0.14:
        filler = rng.choice(RU_FILLERS if lang != "en" else EN_FILLERS)
        tokens.extend(filler)
        labels.extend([1] * len(filler))

    return tokens, labels


def generate_example(rng: random.Random) -> dict:
    # ~55% RU, ~20% EN, ~25% Mixed RU+EN
    lang = rng.choices(["ru", "en", "mixed"], weights=[0.55, 0.20, 0.25])[0]
    # Varied lengths including long texts for chunked training
    bucket = rng.choices(
        ["ultra_short", "short", "medium", "long"],
        weights=[0.18, 0.32, 0.32, 0.18],
    )[0]

    # 25% hard negative / completely clean examples (all KEEP)
    if rng.random() < 0.25:
        if rng.random() < 0.35:
            words = tokenize_words(rng.choice(HARD_NEGATIVES))
            bucket = "short"
        else:
            words = build_multi_sentence(rng, lang, bucket)
        return {
            "tokens": words,
            "labels": [0] * len(words),
            "lang": lang,
            "bucket": bucket,
            "is_clean": True,
        }

    clean_words = build_multi_sentence(rng, lang, bucket)
    tokens, labels = inject_disfluencies(rng, clean_words, lang)
    return {
        "tokens": tokens,
        "labels": labels,
        "lang": lang,
        "bucket": bucket,
        "is_clean": False,
    }


def write_jsonl(path: str, rows: List[dict]) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        for row in rows:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate RU/EN/mixed disfluency dataset")
    parser.add_argument("--out-dir", default="cleaner/data", help="Output directory")
    parser.add_argument("--train", type=int, default=24000, help="Number of train examples")
    parser.add_argument("--val", type=int, default=3000, help="Number of validation examples")
    parser.add_argument("--test", type=int, default=3000, help="Number of test examples")
    parser.add_argument("--seed", type=int, default=42, help="Random seed")
    args = parser.parse_args()

    rng = random.Random(args.seed)
    splits = [("train", args.train), ("val", args.val), ("test", args.test)]

    for name, count in splits:
        rows = [generate_example(rng) for _ in range(count)]
        out_path = os.path.join(args.out_dir, f"{name}.jsonl")
        write_jsonl(out_path, rows)

        lang_counts = {"ru": 0, "en": 0, "mixed": 0}
        bucket_counts = {"ultra_short": 0, "short": 0, "medium": 0, "long": 0}
        total_tokens = 0
        total_deleted = 0
        for r in rows:
            lang_counts[r["lang"]] += 1
            bucket_counts[r["bucket"]] += 1
            total_tokens += len(r["tokens"])
            total_deleted += sum(r["labels"])

        del_pct = 100.0 * total_deleted / max(1, total_tokens)
        print(
            f"[{name}] {count} examples -> {out_path} | "
            f"langs={lang_counts} | buckets={bucket_counts} | delete_ratio={del_pct:.1f}%"
        )


if __name__ == "__main__":
    main()
