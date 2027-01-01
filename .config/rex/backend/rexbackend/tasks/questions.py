"""The same decision form contract at the project prompt and on the board host."""
from . import jsonx
from .values import casefold, collapse, fail, has_control, trim


def text(value, field, *, single_line=False):
    if not isinstance(value, str) or not trim(value):
        fail(f"{field} needs nonempty text")
    value = trim(value)
    if has_control(value if single_line else value.translate({9: None, 10: None, 13: None})):
        fail(f"{field} must be a single line" if single_line else f"{field} contains control characters")
    return value


def fields(row, label, allowed):
    if not isinstance(row, dict):
        fail(f"{label} must be an object")
    for key in row:
        if key not in allowed:
            fail(f"{label} has an unexpected field: {key}")


def validate(raw):
    # The Rex action accepts scalar arguments. Direct store callers use arrays.
    if isinstance(raw, str):
        try:
            raw = jsonx.decode(raw)
        except (ValueError, RecursionError) as error:
            fail(f"Invalid questions JSON: {error}")
    if not isinstance(raw, list) or not raw:
        fail("Supply a nonempty questions array. Use --text PROMPT or --questions JSON")
    result = []
    for i, row in enumerate(raw, 1):
        label = f"Question {i}"
        fields(row, label, ("type", "prompt", "options", "allow_other"))
        kind = row.get("type")
        if kind not in ("text", "single", "multiple"):
            fail(f"{label} needs type text, single or multiple")
        entry = {"type": kind, "prompt": text(row.get("prompt"), f"{label} prompt")}
        if kind == "text":
            if "options" in row or "allow_other" in row:
                fail(f"{label} takes text and cannot have options or allow_other")
        else:
            other, options = row.get("allow_other", False), row.get("options")
            if not isinstance(other, bool):
                fail(f"{label} allow_other must be true or false")
            if not isinstance(options, list) or len(options) < (1 if other else 2):
                fail(f"{label} needs an options array with at least two choices including any write-in")
            options = [text(option, f"{label} option {j}", single_line=True)
                       for j, option in enumerate(options, 1)]
            names = {casefold(collapse(option)) for option in options}
            if len(names) != len(options) or (other and "other" in names):
                fail(f"{label} needs distinct options, including Other when enabled")
            entry["options"] = options
            if other:
                entry["allow_other"] = True
        result.append(entry)
    return result


def numbered(form, i):
    return (f"{i}. " if len(form) > 1 else "") + form[i - 1]["prompt"]


def request(raw):
    form = validate(raw)
    lines = []
    for i, question in enumerate(form, 1):
        lines.append(numbered(form, i))
        if "options" in question:
            instruction = "Choose one" if question["type"] == "single" else "Choose one or more"
            options = question["options"] + (["Other (write in)"] if question.get("allow_other") else [])
            lines.append(instruction + " · " + " / ".join(options))
    return {"decision_questions": form, "decision_request": "\n".join(lines)}


def read(form, text):
    """The structured answer in a written one, or None when it is the user's own words."""
    if len(form) != 1:
        return None
    question, text = form[0], trim(text)
    if question["type"] == "text":
        return [{"text": text}]
    options = question["options"]
    names = {casefold(collapse(option)): option for option in options}

    def one(part):
        part = trim(part)
        number = int(part) if part.isascii() and part.isdigit() and len(part) < 4 else 0
        return names.get(casefold(collapse(part))) or (options[number - 1] if 0 < number <= len(options) else None)
    found = [one(text)]
    if not found[0] and question["type"] == "multiple":
        found = [one(part) for part in text.replace("\n", ",").split(",") if trim(part)]
    if found and all(found):
        return [{"choices": list(dict.fromkeys(found))}]
    return [{"other": text}] if question.get("allow_other") else None


def answers(form, raw):
    """Validate all answers before closing a question or handing the task back."""
    if not isinstance(raw, list) or len(raw) != len(form):
        fail(f"Answer all {len(form)} questions before saving")
    result, lines = [], []
    for i, (question, row) in enumerate(zip(form, raw), 1):
        label = f"Answer {i}"
        entry = {"type": question["type"], "prompt": question["prompt"]}
        if question["type"] == "text":
            fields(row, label, ("text",))
            value = entry["text"] = text(row.get("text"), label)
        else:
            fields(row, label, ("choices", "other"))
            choices = row.get("choices", [])
            if (not isinstance(choices, list) or any(c not in question["options"] for c in choices)
                    or len(set(choices)) != len(choices)):
                fail(f"{label} must use distinct choices from the list")
            selected = [c for c in question["options"] if c in choices]
            if selected:
                entry["choices"] = selected
            if "other" in row:
                if not question.get("allow_other"):
                    fail(f"{label} does not accept a write-in")
                entry["other"] = text(row["other"], f"{label} for Other")
                selected = selected + ["Other: " + entry["other"]]
            if question["type"] == "single" and len(selected) != 1:
                fail(f"{label} needs exactly one choice")
            if not selected:
                fail(f"{label} needs at least one choice")
            value = " · ".join(selected)
        result.append(entry)
        lines.append(numbered(form, i) + "\n" + value)
    return result, "\n\n".join(lines)
