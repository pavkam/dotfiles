"""Read repository activity through the user's GitHub or GitLab CLI."""
import concurrent.futures
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
from email.parser import Parser
from urllib.parse import quote, urlsplit

LIMIT = 30
PULL_PAGE_SIZE = 100


class NotFound(ValueError):
    pass


def remote_project(url):
    if "://" not in url:
        match = re.fullmatch(r"(?:[^/@:]+@)?([\w.-]+):(.+)", url)
        if not match:
            return None
        url = "ssh://%s/%s" % match.groups()
    parsed = urlsplit(url)
    host = parsed.hostname or ""
    if parsed.scheme not in {"https", "http", "ssh", "git"} or not re.fullmatch(r"[\w.-]+", host):
        return None
    path = parsed.path.strip("/").removesuffix(".git")
    if not re.fullmatch(r"[\w.-]+(?:/[\w.-]+)+", path) or any(p in {".", ".."} for p in path.split("/")):
        return None
    if host in {"github.com", os.getenv("GH_HOST")} and path.count("/") == 1:
        return "GitHub", host, path
    if host in {"gitlab.com", os.getenv("GITLAB_HOST")}:
        return "GitLab", host, path
    return None


def detect(root, head):
    def git(*args):
        result = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, timeout=4)
        return result.stdout.strip() if result.returncode == 0 else ""
    names = git("remote").splitlines()
    upstream = git("config", "--get", "branch." + head + ".remote")
    for remote in dict.fromkeys([upstream, "origin", *names]):
        if remote in names:
            project = remote_project(git("remote", "get-url", remote))
            if project:
                provider, host, path = project
                if shutil.which("gh" if provider == "GitHub" else "glab"):
                    return dict(provider=provider, host=host, path=path, remote=remote)
    return {}


def output(argv):
    env = dict(os.environ, GH_PROMPT_DISABLED="1", GIT_TERMINAL_PROMPT="0", NO_COLOR="1")
    try:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8",
                                errors="replace", timeout=12, env=env)
    except subprocess.TimeoutExpired:
        raise ValueError("Request timed out") from None
    if result.returncode:
        err = result.stderr.lower()
        if "rate limit" in err or "429" in err:
            raise ValueError("Rate limited. Try again later")
        if any(word in err for word in ("401", "403", "auth login", "not logged", "authenticate")):
            raise ValueError("Check " + argv[0] + " authentication and repository access")
        if "404" in err:
            raise NotFound("Unavailable for this repository")
        raise ValueError(argv[0] + " request failed")
    return result.stdout


def request(argv):
    return json.loads(output(argv))


def clean(value, limit=220):
    text = re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", str(value or ""))
    return " ".join(text.split())[:limit]


def utc_time(value):
    """Keep provider instants intact for the shared viewer clock."""
    text = clean(value)
    if not text or text.endswith("Z"):
        return text
    try:
        instant = datetime.datetime.fromisoformat(text)
    except ValueError:
        return text
    if instant.tzinfo is None:
        return text
    return instant.astimezone(datetime.timezone.utc).isoformat().replace("+00:00", "Z")


def ref_label(ref):
    match = re.fullmatch(r"refs/merge-requests/(\d+)/(?:head|merge)", ref)
    return "MR !" + match[1] if match else ref


class Repository:
    def __init__(self, project):
        self.github = project["provider"] == "GitHub"
        self.host = project["host"]
        path = project["path"]
        self.path = path
        self.endpoint = "repos/" + path if self.github else "projects/" + quote(path, safe="")

    def api(self, resource):
        tool = "gh" if self.github else "glab"
        return request([tool, "api", "--hostname", self.host, self.endpoint + "/" + resource])

    def rest_page(self, resource, cursor, *, global_endpoint=False, per_page=LIMIT):
        page = int(cursor or 1)
        if page < 1:
            raise ValueError("Invalid page")
        sep = "&" if "?" in resource else "?"
        path = resource if global_endpoint else f"{self.endpoint}/{resource}"
        endpoint = f"{path}{sep}per_page={per_page}&page={page}"
        tool = "gh" if self.github else "glab"
        response = output([tool, "api", "--hostname", self.host, "--include", endpoint])
        head, _, body = response.partition("\n\n")
        headers = Parser().parsestr(head.partition("\n")[2])
        more = headers.get("X-Next-Page") or any('rel="next"' in link for link in headers.get_all("Link", []))
        return json.loads(body), str(page + 1) if more else None

    def github_issues(self, cursor):
        owner, name = self.path.split("/")
        query = """query($owner:String!, $name:String!, $size:Int!, $after:String) {
          repository(owner:$owner, name:$name) {
            issues(first:$size, after:$after, states:[OPEN], orderBy:{field:CREATED_AT,direction:DESC}) {
              nodes { number title state url }
              pageInfo { hasNextPage endCursor }
            }
          }
        }"""
        args = ["gh", "api", "--hostname", self.host, "graphql", "-f", "query=" + query,
                "-f", "owner=" + owner, "-f", "name=" + name, "-F", f"size={LIMIT}"]
        if cursor:
            args.extend(["-f", "after=" + cursor])
        connection = request(args)["data"]["repository"]["issues"]
        items = [self.entry("issue", r["number"], r["title"], r["state"], r["url"]) for r in connection["nodes"]]
        info = connection["pageInfo"]
        return items, info["endCursor"] if info["hasNextPage"] else None

    def entry(self, kind, number, title, state, url, **fields):
        link = urlsplit(url or "")
        safe_url = url if link.scheme in {"https", "http"} and link.hostname == self.host and not link.username else ""
        return dict(id=f"{kind}:{number}", kind=kind, number=number, title=clean(title),
                    state=clean(state).lower().replace("_", " "), url=safe_url,
                    **{k: v for k, v in fields.items() if v is not None})

    def review(self, r):
        if self.github:
            head, base = r["head"], r["base"]
            merged = bool(r.get("merged_at"))
            state = "merged" if merged else "draft" if r.get("draft") and r["state"] == "open" else r["state"]
            return self.entry("review", r["number"], r["title"], state, r["html_url"],
                              branch=head["ref"], target=base["ref"], sha=head["sha"],
                              same_repo=(head.get("repo") or {}).get("id") == base["repo"]["id"],
                              merged_sha=r.get("merge_commit_sha") if merged else "", updated=utc_time(r["updated_at"]))
        state = "draft" if r.get("draft") and r["state"] == "opened" else r["state"]
        return self.entry("review", r["iid"], r["title"], state, r["web_url"],
                          branch=r["source_branch"], target=r["target_branch"],
                          same_repo=r["source_project_id"] == r["target_project_id"], sha=r.get("sha") or "",
                          merged_sha=r.get("merge_commit_sha") or "", squash_sha=r.get("squash_commit_sha") or "",
                          updated=utc_time(r["updated_at"]))

    def run_entry(self, r):
        if self.github:
            return self.entry("run", r["id"], r["name"], r["conclusion"] or r["status"], r["html_url"],
                              branch=r["head_branch"] or "", sha=r["head_sha"], sequence=r["run_number"],
                              workflow=str(r["workflow_id"]), display_title=clean(r.get("display_title")),
                              updated=utc_time(r["updated_at"]))
        return self.entry("run", r["id"], r.get("name") or ref_label(r["ref"]), r["status"], r["web_url"],
                          branch=r["ref"], sha=r["sha"], sequence=r.get("iid") or r["id"], workflow=r["ref"],
                          updated=utc_time(r["updated_at"]))

    def runs(self, sha):
        if self.github:
            rows = self.api(f"actions/runs?per_page={LIMIT}&head_sha={sha}")["workflow_runs"]
        else:
            rows = self.api(f"pipelines?per_page={LIMIT}&sha={sha}")
        return [self.run_entry(r) for r in rows]

    def run_page(self, cursor, per_page):
        rows, more = self.rest_page("actions/runs" if self.github else "pipelines", cursor, per_page=per_page)
        return [self.run_entry(r) for r in (rows["workflow_runs"] if self.github else rows)], more

    def activity_page(self, section, cursor=None):
        if section == "issues" and self.github:
            items, cursor = self.github_issues(cursor)
        elif section == "issues":
            rows, cursor = self.rest_page("issues?scope=all&state=opened&order_by=updated_at", cursor)
            items = [self.entry("issue", r["iid"], r["title"], r["state"], r["web_url"]) for r in rows]
        elif section == "reviews":
            resource = "pulls?sort=updated&direction=desc" if self.github else "merge_requests?scope=all&order_by=updated_at"
            rows, cursor = self.rest_page(resource + "&state=all", cursor)
            items = [self.review(r) for r in rows]
        elif section == "runs":
            items, cursor = self.run_page(cursor, LIMIT)
        else:
            raise ValueError("Unknown activity group")
        result = {"items": items}
        if cursor:
            result["next_cursor"] = cursor
        return result

    def search_activity(self, query, cursor):
        # Each source advances independently. Keep a failed source at its
        # current page so successful results survive, and Load more can retry.
        sections = ("reviews", "issues", "runs")
        pages = json.loads(cursor) if cursor else dict.fromkeys(sections)
        if not isinstance(pages, dict) or not pages or not pages.keys() <= set(sections):
            raise ValueError("Invalid activity search cursor")
        groups = self.groups({name: lambda name=name: self.search(name, query, pages[name])
                              for name in pages})
        items, remaining, errors = [], {}, []
        for name, group in groups.items():
            items.extend(group["items"])
            if group.get("error"):
                errors.append(f"{name.capitalize()}: {group['error']}")
                remaining[name] = pages[name]
            elif group.get("next_cursor"):
                remaining[name] = group["next_cursor"]
        result = {"items": items}
        if remaining:
            result["next_cursor"] = json.dumps(remaining, separators=(",", ":"))
        if errors:
            result["error"] = " · ".join(errors)
        return result

    def search(self, section, query, cursor=None):
        if section == "activity":
            return self.search_activity(query, cursor)
        if section not in {"reviews", "issues", "runs"}:
            raise ValueError("Unknown search scope")
        if section == "runs":
            # The provider's branch/ref filter is exact. Search the actual run
            # rows so a workflow name, visible status or short SHA works too.
            runs, more = self.run_page(cursor, 100)
            words = query.casefold().split()
            aliases = {"success": "passed", "failure": "failed", "in progress": "running"}

            def matches(run):
                fields = (run["title"], run.get("display_title", ""), run["branch"], ref_label(run["branch"]),
                          run["sha"], f"#{run['sequence']}", f"#{run['number']}", run["state"],
                          aliases.get(run["state"], ""), "CI workflow run" if self.github else "CI pipeline")
                text = " ".join(fields).casefold()
                return all(word in text for word in words)

            items = [run for run in runs if matches(run)]
        elif re.fullmatch(r"[#!]?\d+", query):
            kind = "review" if section == "reviews" else "issue"
            resource = ("pulls" if self.github else "merge_requests") if kind == "review" else "issues"
            try:
                row = self.api(resource + "/" + query.lstrip("#!"))
            except NotFound:
                return {"items": []}
            more = None
            if kind == "review":
                items = [self.review(row)]
            elif "pull_request" in row:
                items = []
            else:
                items = [self.entry(kind, row["number" if self.github else "iid"], row["title"], row["state"],
                                    row["html_url" if self.github else "web_url"])]
        elif self.github:
            review = section == "reviews"
            terms = f"repo:{self.path} is:{'pr' if review else 'issue'} {query}"
            rows, more = self.rest_page("search/issues?q=" + quote(terms, safe=""), cursor, global_endpoint=True)
            items = []
            for row in rows["items"]:
                if ("pull_request" in row) != review or not row["repository_url"].lower().endswith("/repos/" + self.path.lower()):
                    continue
                state = "merged" if row.get("pull_request", {}).get("merged_at") else row["state"]
                items.append(self.entry("review" if review else "issue", row["number"], row["title"],
                                        state, row["html_url"], updated=utc_time(row["updated_at"])))
        else:
            resource = "merge_requests" if section == "reviews" else "issues"
            rows, more = self.rest_page(resource + "?scope=all&state=all&search=" + quote(query, safe=""), cursor)
            items = [self.review(row) if section == "reviews" else
                     self.entry("issue", row["iid"], row["title"], row["state"], row["web_url"]) for row in rows]
        result = {"items": items}
        if more:
            result["next_cursor"] = more
        return result

    def referenced_issues(self, numbers):
        issues = []
        for number in numbers.split(",")[:8]:
            if not number.isdecimal():
                continue
            try:
                row = self.api("issues/" + number)
            except NotFound:
                continue
            if "pull_request" not in row:
                issues.append(self.entry("issue", row["number" if self.github else "iid"], row["title"],
                                         row["state"], row["html_url" if self.github else "web_url"]))
        return issues

    def commit(self, sha, refs=""):
        if not re.fullmatch(r"[0-9a-fA-F]{40,64}", sha):
            raise ValueError("Invalid commit ID")
        path = f"commits/{sha}/pulls" if self.github else f"repository/commits/{sha}/merge_requests"
        return self.groups({"reviews": lambda: {"items": [self.review(row) for row in self.api(path)]},
                            "issues": lambda: {"items": self.referenced_issues(refs)},
                            "runs": lambda: {"items": self.runs(sha)}})

    def jobs(self, number):
        items = []
        for page in range(1, sys.maxsize):
            resource = f"actions/runs/{number}/jobs" if self.github else f"pipelines/{number}/jobs"
            rows = self.api(f"{resource}?per_page=100&page={page}")
            if self.github:
                rows = rows["jobs"]
            for r in rows:
                seconds = r.get("duration")
                if self.github and r.get("started_at") and r.get("completed_at"):
                    start, end = (datetime.datetime.fromisoformat(r[key].replace("Z", "+00:00"))
                                  for key in ("started_at", "completed_at"))
                    seconds = (end - start).total_seconds()
                duration = None
                if seconds is not None:
                    minutes, seconds = divmod(max(0, int(seconds)), 60)
                    duration = f"{minutes}m {seconds}s" if minutes else f"{seconds}s"
                steps = [{"number": s.get("number", i), "title": clean(s["name"]),
                          "state": clean(s.get("conclusion") or s["status"]).lower().replace("_", " "),
                          "started": utc_time(s.get("started_at")), "finished": utc_time(s.get("completed_at"))}
                         for i, s in enumerate(r.get("steps") or [], 1)]
                items.append(self.entry("job", r["id"], r["name"], r.get("conclusion") or r["status"],
                                        r.get("html_url") or r.get("web_url"), stage=clean(r.get("stage")),
                                        steps=steps, reason=clean(r.get("failure_reason")),
                                        allowed=r.get("allow_failure") and r["status"] == "failed", duration=duration))
            if len(rows) < 100:
                order = {"failure": 0, "failed": 0, "timed out": 0, "running": 1, "in progress": 1,
                         "pending": 2, "queued": 2, "manual": 2}
                return sorted(items, key=lambda job: (order.get(job["state"], 3), bool(job.get("allowed"))))

    def log(self, number, step=None):
        if self.github:
            argv = ["gh", "run", "view", "--repo", f"{self.host}/{self.path}", "--job", str(number), "--log"]
        else:
            argv = ["glab", "api", "--hostname", self.host, f"{self.endpoint}/jobs/{number}/trace"]
        try:
            raw = output(argv)
        except ValueError as exc:
            if isinstance(exc, NotFound) or str(exc).endswith("request failed"):
                return {"error": "Log unavailable. Retry after the job finishes."}
            raise
        # Terminal escapes from build output must never reach the reader.
        raw = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", raw)
        raw = re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", raw)
        lines, approximate = [], False
        for line in raw.splitlines():
            if self.github:
                parts = line.split("\t", 2)
                name, line = (clean(parts[1]), parts[2]) if len(parts) == 3 else ("UNKNOWN STEP", line)
                if step and (name == "UNKNOWN STEP" or step.get("duplicate") and name == step["title"]):
                    # Some run archives contain only the combined job log. The
                    # API records whole seconds, so boundary lines can overlap.
                    start, end = step["started"][:19], step["finished"][:19]
                    if not start or not start <= line[:19] <= (end or "9999"):
                        continue
                    approximate = True
                elif step and name != step["title"]:
                    continue
            lines.append(line)
        if not lines:
            return {"error": "No step output available. Try All output." if step else "No log available yet."}
        text = "\n".join(lines[-2000:])
        return {"text": text[-128000:], "approximate": approximate,
                "truncated": len(lines) > 2000 or len(text) > 128000}

    def pull_page(self, number, section, cursor=None):
        """Keep patches out of the list response, including for large PRs."""
        if section == "commits":
            rows, more = self.rest_page(f"pulls/{int(number)}/commits", cursor, per_page=PULL_PAGE_SIZE)
            items = []
            for row in rows:
                commit = row["commit"]
                author = commit.get("author") or {}
                sha = row["sha"]
                if not re.fullmatch(r"[a-fA-F0-9]{40,64}", sha):
                    raise ValueError("Invalid commit ID")
                items.append(dict(id=sha, subject=clean(commit["message"].partition("\n")[0]),
                                  url=f"https://{self.host}/{self.path}/commit/{sha}",
                                  author=clean(author.get("name")), date=utc_time(author.get("date"))))
        elif section == "files":
            rows, more = self.file_page(number, cursor)
            return self.file_list(rows, more, cursor)
        elif section == "runs" and re.fullmatch(r"[a-fA-F0-9]{40,64}", str(number)):
            rows, more = self.rest_page(f"actions/runs?head_sha={number}", cursor, per_page=PULL_PAGE_SIZE)
            items = [self.run_entry(r) for r in rows["workflow_runs"]]
        else:
            raise ValueError("Invalid pull request section")
        result = {"items": items}
        if more:
            result["next_cursor"] = more
        return result

    @staticmethod
    def file_list(rows, more, cursor):
        # A one-file page retrieves just this patch when the reader opens.
        offset = (int(cursor or 1) - 1) * PULL_PAGE_SIZE
        items = [dict(path=r["filename"], previous=r.get("previous_filename") or "",
                      added=r["additions"], removed=r["deletions"], status=r["status"],
                      index=offset + i, blob=r["sha"]) for i, r in enumerate(rows, 1)]
        return dict(items=items, next_cursor=more) if more else dict(items=items)

    def revision(self, sha):
        if not re.fullmatch(r"[a-fA-F0-9]{40,64}", sha):
            raise ValueError("Invalid commit ID")
        row, more = self.rest_page(f"commits/{sha}", None, per_page=PULL_PAGE_SIZE)
        commit = row["commit"]
        author = commit.get("author") or {}
        title, _, body = commit["message"].partition("\n")
        return dict(title=clean(title), body=body.strip()[:16000], author=clean(author.get("name")),
                    fields=[["Commit", sha], ["Created", utc_time(author.get("date"))]],
                    files=self.file_list(row["files"], more, None))

    def file_page(self, number, cursor, per_page=PULL_PAGE_SIZE):
        if re.fullmatch(r"[a-fA-F0-9]{40,64}", str(number)):
            row, more = self.rest_page(f"commits/{number}", cursor, per_page=per_page)
            return row["files"], more
        return self.rest_page(f"pulls/{int(number)}/files", cursor, per_page=per_page)

    def file_patch(self, number, index, blob, path):
        rows, _ = self.file_page(number, index, per_page=1)
        for row in rows:
            if row["filename"] == path and row["sha"] == blob:
                patch = row.get("patch")
                if not patch:
                    return {"error": "GitHub supplied no text patch for this file."}
                # Keep tabs and line breaks but never pass terminal control sequences.
                patch = re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", patch)
                return {"text": patch[:256000], "truncated": len(patch) > 256000}
        return {"error": "File changed. Refresh the overview and try again."}

    def detail(self, kind, number):
        if kind == "job":
            path = "actions/jobs/" if self.github else "jobs/"
            row = self.api(path + str(number))
            fields = []
            for key, label in (("started_at", "Started"), ("completed_at", "Finished"),
                               ("finished_at", "Finished"), ("failure_reason", "Reason")):
                if row.get(key):
                    fields.append([label, clean(row[key]) if label == "Reason" else utc_time(row[key])])
            return {"title": clean(row["name"]), "fields": fields, "state": row.get("conclusion") or row["status"],
                    "steps": [{"title": clean(s["name"]), "state": s.get("conclusion") or s["status"]}
                              for s in row.get("steps", [])]}
        resource = "issues" if kind == "issue" else ("pulls" if self.github else "merge_requests")
        row = self.api(f"{resource}/{number}")
        author = row.get("user" if self.github else "author") or {}
        detail = {"title": clean(row["title"]), "body": (row.get("body") or row.get("description") or "")[:16000],
                  "state": row["state"], "author": clean(author.get("login" if self.github else "username")),
                  "fields": [[label, utc_time(row[key])] for key, label in
                             (("created_at", "Created"), ("updated_at", "Updated")) if row.get(key)]}
        if kind == "review":
            review = self.review(row)
            detail.update(state=review["state"], branch=review["branch"], target=review["target"])
            if review["sha"]:
                detail["fields"].append(["Head", review["sha"][:8]])
            if self.github:
                detail.update(commits_total=row.get("commits"), files_total=row.get("changed_files"),
                              additions=row.get("additions"), deletions=row.get("deletions"))
                groups = {"files": lambda: self.pull_page(number, "files"),
                          "commits": lambda: self.pull_page(number, "commits")}
                for name, sha in (("runs", review["sha"]), ("merged_runs", review.get("merged_sha"))):
                    if sha and (name == "runs" or sha != review["sha"]):
                        detail[name + "_sha"] = sha
                        groups[name] = lambda sha=sha: self.pull_page(sha, "runs")
                detail.update(self.groups(groups))
            else:
                pipeline = row.get("head_pipeline") or row.get("pipeline")
                if pipeline:
                    detail["checks"] = [{"title": "Pipeline", "state": clean(pipeline["status"])}]
        return detail

    @staticmethod
    def groups(groups):
        result = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(groups)) as pool:
            futures = {name: pool.submit(get) for name, get in groups.items()}
            for name, future in futures.items():
                try:
                    result[name] = future.result()
                except (ValueError, OSError, KeyError) as exc:
                    result[name] = {"error": str(exc), "items": []}
        return result


def main(args):
    mode, *params = args
    if mode == "detect":
        return detect(*params)
    repo = Repository(json.loads(params[0]))
    if mode == "activity":
        return repo.groups({name: lambda section=name: repo.activity_page(section)
                            for name in ("reviews", "issues", "runs")})
    if mode == "search":
        return repo.search(*params[1:])
    if mode == "page":
        return repo.activity_page(*params[1:])
    if mode == "commit":
        return repo.commit(*params[1:])
    if mode in {"issues", "reviews", "runs"}:
        return repo.activity_page(mode)
    if mode == "revision":
        return repo.revision(params[1])
    if mode == "pull_page":
        return repo.pull_page(*params[1:])
    if mode == "file_patch":
        return repo.file_patch(*params[1:])
    if mode == "jobs":
        return {"items": repo.jobs(int(params[1]))}
    if mode == "run":
        number = int(params[1])
        path = "actions/runs/" if repo.github else "pipelines/"
        return repo.groups({"run": lambda: repo.run_entry(repo.api(path + str(number))),
                            "checks": lambda: {"items": repo.jobs(number)}})
    if mode == "log":
        return repo.log(int(params[1]), json.loads(params[2]) if len(params) > 2 else None)
    return repo.detail(mode, int(params[1]))

