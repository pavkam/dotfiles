"""Exercise the Files provider adapter with deterministic CLI responses."""
import sys
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.files import hosted


class HostedTests(unittest.TestCase):
    def setUp(self):
        self.gh = hosted.Repository(dict(provider="GitHub", host="github.com", path="org/repo"))
        self.gl = hosted.Repository(dict(provider="GitLab", host="gitlab.com", path="org/group/repo"))

    def test_remote_detection(self):
        with tempfile.TemporaryDirectory() as root:
            def git(*args):
                subprocess.run(["git", "-C", root, *args], check=True, capture_output=True)
            git("init", "-q")
            git("remote", "add", "origin", "git@github.com:org/repo.git")
            git("remote", "add", "team", "ssh://git@gitlab.com/org/group/repo.git")
            git("config", "branch.topic.remote", "team")
            with patch.object(hosted.shutil, "which", side_effect=lambda name: name):
                self.assertEqual(hosted.detect(root, "topic"), dict(provider="GitLab", host="gitlab.com",
                                                                    path="org/group/repo", remote="team"))
            with patch.object(hosted.shutil, "which", side_effect=lambda name: name == "gh"):
                self.assertEqual(hosted.detect(root, "topic")["remote"], "origin")
            with patch.object(hosted.shutil, "which", return_value=None):
                self.assertEqual(hosted.detect(root, "topic"), {})
        self.assertIsNone(hosted.remote_project("/tmp/local/repo"))
        self.assertIsNone(hosted.remote_project("https://gitlab.com/../group/repo"))
        with patch.dict(os.environ, GH_HOST="code.example.com"):
            self.assertEqual(hosted.remote_project("https://user@code.example.com/org/repo.git"),
                             ("GitHub", "code.example.com", "org/repo"))

    def test_review_relationships(self):
        row = dict(head=dict(sha="abc", ref="topic", repo=dict(id=2)), base=dict(ref="main", repo=dict(id=1)),
                   title="A review", number=1, state="open", draft=True, html_url="https://github.com/org/repo/pull/1",
                   merge_commit_sha="merge", updated_at="2026-01-01")
        review = self.gh.review(row)
        self.assertFalse(review["same_repo"])
        self.assertEqual((review["state"], review["merged_sha"]), ("draft", ""))
        row.update(state="closed", merged_at="2026-01-01")
        self.assertEqual(self.gh.review(row)["merged_sha"], "merge")

    def test_pull_details_use_exact_revisions_and_keep_independent_sections(self):
        head, merge = "a" * 40, "b" * 40
        pr = dict(head=dict(sha=head, ref="topic"), base=dict(ref="main", repo=dict(id=1)),
                  title="Feature", number=4, state="closed", html_url="", merged_at="2026-01-01",
                  merge_commit_sha=merge, updated_at="", changed_files=101, commits=1, additions=8, deletions=3)
        file = dict(filename="a.txt", previous_filename="old", status="renamed", additions=8,
                    deletions=3, sha="blob", patch="@@ -1 +1 @@\n+example")
        commit = dict(message="Update\n\nBody", author=dict(name="Ada", date="2026-01-01"))

        def page(resource, cursor, per_page):
            if resource == "pulls/4/files":
                return [file], "2"
            if resource == "pulls/4/commits":
                return [dict(sha=head, commit=commit)], None
            if resource == "actions/runs?head_sha=" + merge:
                raise ValueError("Access denied")
            self.assertEqual(resource, "actions/runs?head_sha=" + head)
            runs = [dict(id=i, run_number=i - 100, workflow_id=7, name="Test", head_sha=head, head_branch="topic",
                         html_url="", conclusion="success", updated_at="") for i in [102, 101]]
            return {"workflow_runs": runs}, None

        with patch.object(self.gh, "api", return_value=pr), patch.object(self.gh, "rest_page", side_effect=page):
            detail = self.gh.detail("review", 4)
        self.assertEqual(detail["merged_runs"]["error"], "Access denied")
        self.assertEqual([r["sequence"] for r in detail["runs"]["items"]], [2, 1])
        self.assertEqual(detail["commits"]["items"][0]["subject"], "Update")
        self.assertEqual(detail["files_total"], 101)
        self.assertEqual(detail["files"]["next_cursor"], "2")
        self.assertNotIn("patch", detail["files"]["items"][0])
        with patch.object(self.gh, "rest_page", return_value=([file], None)) as read:
            row = self.gh.pull_page("4", "files", "2")["items"][0]
            self.assertEqual((row["index"], row["previous"]), (101, "old"))
            self.assertEqual(self.gh.file_patch("4", "101", "blob", "a.txt")["text"], file["patch"])
            read.assert_called_with("pulls/4/files", "101", per_page=1)
            self.assertIn("error", self.gh.file_patch("4", "101", "stale", "a.txt"))
            self.assertIn("error", self.gh.file_patch("4", "101", "blob", "other"))
        with patch.object(self.gh, "rest_page", return_value=(dict(files=[file], commit=commit), None)) as read:
            revision = self.gh.revision(head)
            self.assertEqual(revision["body"], "Body")
            self.assertEqual(revision["files"]["items"][0]["path"], "a.txt")
            del file["patch"]
            self.assertIn("error", self.gh.file_patch(head, "1", "blob", "a.txt"))
            read.assert_called_with("commits/" + head, "1", per_page=1)

    def test_activity_pages_use_provider_continuations(self):
        for repo in (self.gl, self.gh):
            row = (dict(id=5, name="Run", head_branch="main", head_sha="abc", conclusion="success",
                        run_number=3, workflow_id=4, html_url="", updated_at="") if repo.github else
                   dict(id=5, ref="main", sha="abc", status="success", web_url="", updated_at=""))
            rows = [dict(row, id=i) for i in range(hosted.LIMIT)]
            body = json.dumps({"workflow_runs": rows} if repo.github else rows)
            next_header = 'Link: <https://example.org/?page=2>; rel="next"' if repo.github else "X-Next-Page: 2"
            with patch.object(hosted, "output", side_effect=["HTTP/2 200 OK\n" + next_header + "\n\n" + body,
                                                            "HTTP/2 200 OK\n\n" + body]) as output:
                first = repo.activity_page("runs")
                final = repo.activity_page("runs", first["next_cursor"])
            self.assertEqual(len(first["items"]), 30)
            self.assertEqual(len(final["items"]), 30)
            self.assertNotIn("next_cursor", final)
            for i, call in enumerate(output.call_args_list, 1):
                self.assertIn("--include", call.args[0])
                self.assertIn(f"per_page=30&page={i}", call.args[0][-1])

    def test_provider_search_scopes_query_and_uses_its_own_cursor(self):
        row = dict(iid=82, number=82, title="Older issue", state="closed", html_url="", web_url="",
                   repository_url="https://api.github.com/repos/org/repo", updated_at="")
        for repo in (self.gh, self.gl):
            with self.subTest(provider=repo.host):
                response = {"items": [row]} if repo.github else [row]
                with patch.object(repo, "rest_page", return_value=(response, "3")) as read:
                    result = repo.search("issues", "past & present", "2")
                args = read.call_args.args
                self.assertEqual(args[1], "2")
                self.assertIn("past%20%26%20present", args[0])
                self.assertIn("repo%3Aorg%2Frepo" if repo.github else "state=all", args[0])
                self.assertEqual((result["items"][0]["id"], result["next_cursor"]), ("issue:82", "3"))
        with patch.object(self.gl, "api", side_effect=hosted.NotFound):
            self.assertEqual(self.gl.search("reviews", "!121"), {"items": []})

    def test_github_issue_pages_use_opaque_cursors(self):
        def issues(n, next_cursor):
            return {"data": {"repository": {"issues": {
                "nodes": [dict(number=n, title="Issue", state="OPEN", url="")],
                "pageInfo": dict(hasNextPage=bool(next_cursor), endCursor=next_cursor)}}}}
        with patch.object(hosted, "request", side_effect=[issues(1, "cursor+/="), issues(2, None)]) as request:
            first = self.gh.activity_page("issues")
            final = self.gh.activity_page("issues", first["next_cursor"])
        self.assertNotIn("after=cursor+/=", request.call_args_list[0].args[0])
        self.assertIn("after=cursor+/=", request.call_args_list[1].args[0])
        self.assertEqual(final["items"][0]["id"], "issue:2")
        self.assertNotIn("next_cursor", final)

    def test_run_search_matches_names_status_refs_numbers_and_sha(self):
        for repo in (self.gh, self.gl):
            row = dict(id=7001, iid=4, run_number=4, workflow_id=19, name="Graph Update: go_modules",
                       display_title="Dependency refresh", ref="release/v2", head_branch="release/v2",
                       sha="abc123def", head_sha="abc123def", status="success", conclusion="success",
                       web_url="", html_url="", updated_at="")
            item = repo.run_entry(row)
            self.assertEqual((item["number"], item["sequence"], item["workflow"]),
                             (7001, 4, "19" if repo.github else "release/v2"))
            rows = {"workflow_runs": [row]} if repo.github else [row]
            queries = ["go_modules", "passed GRAPH", "RELEASE/v2 abc123", "#4", "7001"]
            queries.append("refresh WORKFLOW" if repo.github else "pipeline update")
            with patch.object(repo, "rest_page", return_value=(rows, "3")) as read:
                for query in queries:
                    with self.subTest(provider=repo.host, query=query):
                        result = repo.search("runs", query, "2")
                        self.assertEqual([item["id"] for item in result["items"]], ["run:7001"])
                        self.assertEqual(result["next_cursor"], "3")
                self.assertEqual(repo.search("runs", "absent"), {"items": [], "next_cursor": "3"})
                read.assert_called_with("actions/runs" if repo.github else "pipelines", None, per_page=100)

    def test_activity_search_keeps_independent_cursors_and_retries_only_failed_sources(self):
        history = []

        def search(section, query, cursor):
            history.append((section, query, cursor))
            if section == "issues" and history.count(("issues", query, cursor)) == 1:
                raise ValueError("Offline")
            if section == "runs" and not cursor:
                return {"items": [], "next_cursor": "2"}
            return {"items": [section]}

        with patch.object(self.gh, "search", side_effect=search):
            first = self.gh.search_activity("build", None)
            self.assertEqual(first["items"], ["reviews"])
            self.assertEqual(first["error"], "Issues: Offline")
            self.assertEqual(json.loads(first["next_cursor"]), {"issues": None, "runs": "2"})
            second = self.gh.search_activity("build", first["next_cursor"])
            self.assertEqual(second, {"items": ["issues", "runs"]})
            self.assertCountEqual(history[3:], [("issues", "build", None), ("runs", "build", "2")])

    def test_exact_commit_lookup_and_partial_access(self):
        sha = "b" * 40
        for repo in (self.gh, self.gl):
            with self.subTest(repo=repo.path):
                def response(argv):
                    endpoint = argv[-1]
                    self.assertIn(sha, endpoint)
                    if repo is self.gl:
                        self.assertIn("org%2Fgroup%2Frepo/", endpoint)
                    if "pipelines?" in endpoint or "actions/runs?" in endpoint:
                        raise ValueError("Check CLI authentication")
                    return []
                with patch.object(hosted, "request", side_effect=response) as request:
                    groups = repo.commit(sha)
                self.assertEqual(request.call_count, 2)
                self.assertEqual(groups["reviews"], {"items": []})
                self.assertIn("authentication", groups["runs"]["error"])
                with self.assertRaises(ValueError):
                    repo.commit("main")

    def test_job_pagination_and_priority(self):
        def job(n, state):
            return dict(id=n, name=f"test {n}", status=state, duration=61, stage="test",
                        web_url=f"https://gitlab.com/org/group/repo/-/jobs/{n}")
        optional = dict(job(102, "failed"), allow_failure=True)
        with patch.object(self.gl, "api", side_effect=[[job(i, "success") for i in range(100)],
                                                       [job(100, "running"), optional, job(101, "failed")]]) as api:
            rows = self.gl.jobs(10)
        self.assertEqual([x.args[0] for x in api.call_args_list],
                         ["pipelines/10/jobs?per_page=100&page=1", "pipelines/10/jobs?per_page=100&page=2"])
        self.assertEqual([r["number"] for r in rows[:3]], [101, 102, 100])
        self.assertEqual((len(rows), rows[0]["duration"], rows[0]["stage"]), (103, "1m 1s", "test"))

    def test_workflow_jobs_and_steps(self):
        job = dict(id=1, name="Build", status="completed", conclusion="success", html_url="https://example.com/job",
                   started_at="2026-01-01T00:00:00Z", completed_at="2026-01-01T00:00:07Z",
                   steps=[dict(name="Compile", conclusion="success", status="completed")])
        with patch.object(self.gh, "api", side_effect=[{"jobs": [job]}, job]):
            row = self.gh.jobs(1)[0]
            detail = self.gh.detail("job", 1)
        self.assertEqual((row["duration"], row["url"]), ("7s", ""))
        self.assertEqual((row["steps"][0]["number"], row["steps"][0]["title"]), (1, "Compile"))
        self.assertEqual(detail["steps"], [dict(title="Compile", state="success")])
        self.assertEqual(detail["fields"], [["Started", job["started_at"]], ["Finished", job["completed_at"]]])

    def test_step_log_matches_name_and_marks_timestamp_fallback(self):
        step = dict(title="Build", started="2026-01-01T00:00:05Z", finished="2026-01-01T00:00:06Z")
        raw = ("Test\tCheckout\t2026-01-01T00:00:05Z other step\n"
               "Test\tBuild\t2026-01-01T00:00:05Z \x1b[91mfirst\x1b[0m\n"
               "Test\tUNKNOWN STEP\t2026-01-01T00:00:06.015Z second\n"
               "Test\tUNKNOWN STEP\t2026-01-01T00:00:07.015Z later\n")
        with patch.object(hosted, "output", return_value=raw) as output:
            result = self.gh.log(12, step)
            output.assert_called_once_with(["gh", "run", "view", "--repo", "github.com/org/repo", "--job", "12", "--log"])
            self.assertTrue(result["approximate"])
            self.assertEqual(result["text"], "2026-01-01T00:00:05Z first\n2026-01-01T00:00:06.015Z second")
            self.assertEqual(len(self.gh.log(12)["text"].splitlines()), 4)
            self.assertIn("error", self.gh.log(12, dict(title="Skipped", started="", finished="")))

    def test_trace_limits_and_unavailable_logs(self):
        with patch.object(hosted, "output", return_value="test\n" * 2100) as output:
            result = self.gl.log(11)
            self.assertTrue(result["truncated"])
            self.assertEqual(len(result["text"].splitlines()), 2000)
            self.assertEqual(output.call_args.args[0][-1], "projects/org%2Fgroup%2Frepo/jobs/11/trace")
        with patch.object(hosted, "output", side_effect=hosted.NotFound()):
            self.assertIn("unavailable", self.gh.log(12)["error"])

    def test_gitlab_job_result_and_timestamp(self):
        row = dict(name="Deploy", status="failed", started_at="2026-01-01T01:30:00.125+01:30",
                   finished_at=None, failure_reason="Timeout")
        with patch.object(self.gl, "api", return_value=row):
            detail = self.gl.detail("job", 10)
        self.assertEqual(detail["state"], "failed")
        self.assertEqual(detail["fields"], [["Started", "2026-01-01T00:00:00.125000Z"], ["Reason", "Timeout"]])
        self.assertEqual(detail["steps"], [])

    def test_commit_issue_numbers_can_be_closed_missing_or_pull_requests(self):
        issue = dict(number=2, title="Fixed issue", state="closed", html_url="https://github.com/org/repo/issues/2")
        with patch.object(self.gh, "api", side_effect=[hosted.NotFound(), issue, {"pull_request": {}}]) as api:
            rows = self.gh.referenced_issues("1,2,3")
        self.assertEqual([c.args[0] for c in api.call_args_list], ["issues/1", "issues/2", "issues/3"])
        self.assertEqual([(r["kind"], r["state"]) for r in rows], [("issue", "closed")])

    def test_gitlab_mr_author_and_current_pipeline(self):
        row = dict(iid=1, title="Review", state="opened", web_url="", updated_at="2026-01-01",
                   source_branch="topic", target_branch="main", source_project_id=1, target_project_id=1,
                   author={"username": "reviewer"}, user={"can_merge": True}, head_pipeline={"status": "running"})
        with patch.object(self.gl, "api", return_value=row):
            result = self.gl.detail("review", 1)
        self.assertEqual((result["author"], result["checks"][0]["state"]), ("reviewer", "running"))


if __name__ == "__main__":
    unittest.main()
