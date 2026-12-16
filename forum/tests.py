import os
import shutil
import tempfile
from unittest import mock

from django.contrib.auth import get_user_model
from django.core.cache import cache
from django.core.files.uploadedfile import SimpleUploadedFile
from django.test import Client, TestCase, override_settings
from django.urls import reverse

from .forms import PostForm, TopicForm
from .models import Forum, Post, Topic
from .sanitizers import sanitize_html

User = get_user_model()

VALID_CONTENT = "This is a valid post content."
PNG_BYTES = b"\x89PNG\r\n\x1a\n" + b"\x00" * 100


class ForumTestCase(TestCase):
    def setUp(self):
        # Rate limit counters live in Redis, reset them for every test
        cache.clear()
        self.alice = User.objects.create_user("alice", "alice@example.com", "S3cure-pass-123")
        self.bob = User.objects.create_user("bob", "bob@example.com", "S3cure-pass-123")
        self.forum = Forum.objects.create(name="Test forum")
        self.client.force_login(self.alice)

    def create_topic(self, author=None, title="Valid topic", content=VALID_CONTENT):
        author = author or self.alice
        topic = Topic.objects.create(forum=self.forum, title=title, author=author)
        Post.objects.create(topic=topic, author=author, content=content)
        return topic


class ModelTests(ForumTestCase):
    def test_one_general_forum_seeded(self):
        seeded = Forum.objects.exclude(pk=self.forum.pk)
        self.assertEqual(list(seeded.values_list("name", flat=True)), ["General"])

    def test_post_stores_author_and_date(self):
        post = self.create_topic().posts.get()
        self.assertEqual(post.author, self.alice)
        self.assertIsNotNone(post.created_at)
        self.assertIsNone(post.edited_at)


class SanitizationTests(TestCase):
    def test_script_removed(self):
        self.assertEqual(sanitize_html("<script>alert(1)</script>Hello"), "Hello")

    def test_event_handler_removed(self):
        self.assertEqual(sanitize_html('<img src=x onerror="alert(1)">'), "")

    def test_javascript_url_removed(self):
        self.assertNotIn("javascript:", sanitize_html('<a href="javascript:alert(1)">x</a>'))

    def test_allowed_formatting_kept(self):
        html = "<p><strong>bold</strong> and <em>italic</em></p>"
        self.assertEqual(sanitize_html(html), html)


class FormValidationTests(TestCase):
    def test_required_fields(self):
        form = TopicForm(data={})
        self.assertIn("title", form.errors)
        self.assertIn("content", form.errors)

    def test_title_too_short(self):
        form = TopicForm(data={"title": "abc", "content": VALID_CONTENT})
        self.assertIn("title", form.errors)

    def test_title_forbidden_characters(self):
        form = TopicForm(data={"title": "<b>Hello</b>", "content": VALID_CONTENT})
        self.assertIn("title", form.errors)

    def test_content_too_long(self):
        form = PostForm(data={"content": "a" * 5001})
        self.assertIn("content", form.errors)

    def test_content_only_script_rejected(self):
        form = PostForm(data={"content": "<script>alert('xss')</script>"})
        self.assertIn("content", form.errors)

    def test_content_sanitized_on_clean(self):
        form = PostForm(data={"content": "<p>Safe text here</p><script>alert(1)</script>"})
        self.assertTrue(form.is_valid())
        self.assertEqual(form.cleaned_data["content"], "<p>Safe text here</p>")


class AccessTests(ForumTestCase):
    def test_anonymous_redirected_to_login(self):
        self.client.logout()
        url = reverse("forum:forum_list")
        response = self.client.get(url)
        self.assertRedirects(response, f"{reverse('accounts:login')}?next={url}")


class ForumListTests(ForumTestCase):
    def test_single_forum_opens_topic_list(self):
        Forum.objects.exclude(pk=self.forum.pk).delete()
        response = self.client.get(reverse("forum:forum_list"), follow=True)
        self.assertRedirects(response, reverse("forum:topic_list", args=[self.forum.pk]))
        self.assertContains(response, "New topic")
        self.assertNotContains(response, "All forums")

    def test_many_forums_listed(self):
        response = self.client.get(reverse("forum:forum_list"))
        self.assertContains(response, "General")
        self.assertContains(response, "Test forum")


class TopicViewTests(ForumTestCase):
    def test_create_topic(self):
        response = self.client.post(
            reverse("forum:topic_create", args=[self.forum.pk]),
            {"title": "My first topic", "content": VALID_CONTENT},
        )
        topic = Topic.objects.get(title="My first topic")
        self.assertRedirects(response, reverse("forum:topic_detail", args=[topic.pk]))
        self.assertEqual(topic.author, self.alice)
        self.assertEqual(topic.posts.get().content, VALID_CONTENT)

    def test_topic_list_shows_topic(self):
        self.create_topic(title="Listed topic")
        response = self.client.get(reverse("forum:topic_list", args=[self.forum.pk]))
        self.assertContains(response, "Listed topic")

    def test_topic_detail_shows_posts(self):
        topic = self.create_topic()
        response = self.client.get(reverse("forum:topic_detail", args=[topic.pk]))
        self.assertContains(response, VALID_CONTENT)
        self.assertContains(response, "alice")

    def test_reply_to_topic(self):
        topic = self.create_topic()
        self.client.force_login(self.bob)
        self.client.post(
            reverse("forum:topic_detail", args=[topic.pk]), {"content": "Reply from Bob here."}
        )
        self.assertEqual(topic.posts.count(), 2)
        self.assertEqual(topic.posts.last().author, self.bob)

    def test_xss_not_rendered(self):
        self.client.post(
            reverse("forum:topic_create", args=[self.forum.pk]),
            {"title": "XSS attempt", "content": "Hello there <script>alert(1)</script>"},
        )
        topic = Topic.objects.get(title="XSS attempt")
        response = self.client.get(reverse("forum:topic_detail", args=[topic.pk]))
        self.assertNotContains(response, "<script>alert(1)</script>")


class PostOwnershipTests(ForumTestCase):
    def setUp(self):
        super().setUp()
        self.topic = self.create_topic()
        self.reply = Post.objects.create(
            topic=self.topic, author=self.alice, content="Second post by Alice."
        )

    def test_author_can_edit(self):
        response = self.client.post(
            reverse("forum:post_edit", args=[self.reply.pk]), {"content": "Edited content here."}
        )
        self.assertRedirects(response, reverse("forum:topic_detail", args=[self.topic.pk]))
        self.reply.refresh_from_db()
        self.assertEqual(self.reply.content, "Edited content here.")
        self.assertIsNotNone(self.reply.edited_at)

    def test_other_user_cannot_edit(self):
        self.client.force_login(self.bob)
        response = self.client.post(
            reverse("forum:post_edit", args=[self.reply.pk]), {"content": "Hacked by Bob!!!"}
        )
        self.assertEqual(response.status_code, 403)
        # Styled error page instead of Django's bare "403 Forbidden"
        self.assertContains(response, "Access denied", status_code=403)
        self.reply.refresh_from_db()
        self.assertEqual(self.reply.content, "Second post by Alice.")

    def test_author_can_delete_reply(self):
        self.client.post(reverse("forum:post_delete", args=[self.reply.pk]))
        self.assertFalse(Post.objects.filter(pk=self.reply.pk).exists())
        self.assertTrue(Topic.objects.filter(pk=self.topic.pk).exists())

    def test_deleting_first_post_deletes_topic(self):
        first = self.topic.posts.first()
        self.client.post(reverse("forum:post_delete", args=[first.pk]))
        self.assertFalse(Topic.objects.filter(pk=self.topic.pk).exists())

    def test_other_user_cannot_delete(self):
        self.client.force_login(self.bob)
        response = self.client.post(reverse("forum:post_delete", args=[self.reply.pk]))
        self.assertEqual(response.status_code, 403)
        self.assertTrue(Post.objects.filter(pk=self.reply.pk).exists())

    def test_staff_can_delete(self):
        self.bob.is_staff = True
        self.bob.save()
        self.client.force_login(self.bob)
        self.client.post(reverse("forum:post_delete", args=[self.reply.pk]))
        self.assertFalse(Post.objects.filter(pk=self.reply.pk).exists())


class SpamProtectionTests(ForumTestCase):
    def test_sixth_post_in_a_minute_is_blocked(self):
        topic = self.create_topic()
        url = reverse("forum:topic_detail", args=[topic.pk])
        for i in range(5):
            response = self.client.post(url, {"content": f"Reply number {i} here."})
            self.assertEqual(response.status_code, 302)
        response = self.client.post(url, {"content": "One reply too many."})
        self.assertEqual(response.status_code, 429)
        # Error message uses Bootstrap's red alert (messages.ERROR -> "danger")
        self.assertContains(response, "alert-danger", status_code=429)
        self.assertEqual(topic.posts.count(), 6)  # first post + 5 replies

    def test_too_large_request_rejected(self):
        topic = self.create_topic()
        response = self.client.post(
            reverse("forum:topic_detail", args=[topic.pk]), {"content": "a" * 300_000}
        )
        self.assertEqual(response.status_code, 400)


class SecurityHeaderTests(ForumTestCase):
    def test_csp_header_present(self):
        response = self.client.get(reverse("forum:forum_list"))
        self.assertIn("default-src 'self'", response.headers["Content-Security-Policy"])

    def test_csp_allows_no_external_sources(self):
        response = self.client.get(reverse("forum:forum_list"))
        csp = response.headers["Content-Security-Policy"]
        self.assertNotIn("http", csp)
        self.assertNotIn("unsafe", csp)

    def test_pages_load_nothing_from_other_domains(self):
        topic = self.create_topic()
        for url in [
            reverse("forum:topic_list", args=[self.forum.pk]),
            reverse("forum:topic_detail", args=[topic.pk]),
        ]:
            html = self.client.get(url).content.decode()
            self.assertNotRegex(html, r'(src|href)="(https?:)?//')

    def test_other_security_headers(self):
        response = self.client.get(reverse("accounts:login"), follow=True)
        expected = {
            "X-Frame-Options": "DENY",
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "same-origin",
            "Cross-Origin-Opener-Policy": "same-origin",
            "Cross-Origin-Resource-Policy": "same-origin",
        }
        for name, value in expected.items():
            self.assertEqual(response.headers[name], value, name)
        self.assertIn("camera=()", response.headers["Permissions-Policy"])

    @override_settings(SECURE_HSTS_SECONDS=31536000, SECURE_HSTS_INCLUDE_SUBDOMAINS=True)
    def test_hsts_sent_over_https(self):
        response = self.client.get(reverse("forum:forum_list"), secure=True)
        self.assertEqual(
            response.headers["Strict-Transport-Security"], "max-age=31536000; includeSubDomains"
        )


@override_settings(CORS_ALLOWED_ORIGINS=["https://app.example.com"])
class CorsTests(ForumTestCase):
    def get_from(self, origin):
        return self.client.get(reverse("forum:forum_list"), headers={"origin": origin})

    def test_own_domain_allowed(self):
        response = self.get_from("https://app.example.com")
        self.assertEqual(response.headers["Access-Control-Allow-Origin"], "https://app.example.com")

    def test_other_domains_not_allowed(self):
        # Also a lookalike domain, a subdomain and plain HTTP
        for origin in [
            "https://evil.example",
            "https://app.example.com.evil.example",
            "https://sub.app.example.com",
            "http://app.example.com",
            "null",
        ]:
            response = self.get_from(origin)
            self.assertNotIn("Access-Control-Allow-Origin", response.headers, origin)

    def test_preflight_from_other_domain_not_allowed(self):
        response = self.client.options(
            reverse("forum:forum_list"),
            headers={"origin": "https://evil.example", "access-control-request-method": "POST"},
        )
        self.assertNotIn("Access-Control-Allow-Origin", response.headers)


class ErrorPageTests(ForumTestCase):
    def assertNoDetails(self, response):
        for text in ["Traceback", "DEBUG", "Django", "Exception", "secret-detail"]:
            self.assertNotContains(response, text, status_code=response.status_code)

    def test_404_page(self):
        response = self.client.get("/no-such-page/")
        self.assertContains(response, "404 - Page not found", status_code=404)
        self.assertNoDetails(response)

    def test_400_page(self):
        response = self.client.get("/", headers={"host": "evil.example"})
        self.assertContains(response, "400 - Bad request", status_code=400)
        self.assertNoDetails(response)

    def test_csrf_failure_page(self):
        client = Client(enforce_csrf_checks=True)
        response = client.post(reverse("accounts:login"), {"username": "a", "password": "b"})
        self.assertContains(response, "403 - Request rejected", status_code=403)
        self.assertNoDetails(response)

    def test_500_page_hides_exception(self):
        self.client.raise_request_exception = False
        with (
            mock.patch("forum.views.list", side_effect=RuntimeError("secret-detail"), create=True),
            self.assertLogs("django.request", "ERROR"),
        ):
            response = self.client.get(reverse("forum:forum_list"))
        self.assertContains(response, "500 - Server error", status_code=500)
        self.assertNoDetails(response)


class AdminModerationTests(ForumTestCase):
    def setUp(self):
        super().setUp()
        self.admin = User.objects.create_superuser("admin", "admin@example.com", "S3cure-pass-123")
        self.client.force_login(self.admin)
        self.topic = self.create_topic()
        self.post = self.topic.posts.get()

    def test_admin_lists_posts_and_users(self):
        response = self.client.get(reverse("admin:forum_post_changelist"))
        self.assertContains(response, VALID_CONTENT)
        response = self.client.get(reverse("admin:accounts_customuser_changelist"))
        self.assertContains(response, "alice")

    def test_admin_edit_is_sanitized(self):
        response = self.client.post(
            reverse("admin:forum_post_change", args=[self.post.pk]),
            {
                "topic": self.topic.pk,
                "author": self.alice.pk,
                "content": "<p>Moderated text here</p><script>alert(1)</script>",
            },
        )
        self.assertEqual(response.status_code, 302)
        self.post.refresh_from_db()
        self.assertEqual(self.post.content, "<p>Moderated text here</p>")


class AttachmentTests(ForumTestCase):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        # Uploaded files go to a temporary folder, not to the project
        cls.media_root = tempfile.mkdtemp()
        cls.enterClassContext(override_settings(MEDIA_ROOT=cls.media_root))
        cls.addClassCleanup(shutil.rmtree, cls.media_root, ignore_errors=True)

    def form_with_file(self, name, data):
        return PostForm(
            data={"content": VALID_CONTENT},
            files={"attachment": SimpleUploadedFile(name, data)},
        )

    def post_with_file(self, topic):
        return Post.objects.create(
            topic=topic, author=self.alice, content=VALID_CONTENT,
            attachment=SimpleUploadedFile("photo.png", PNG_BYTES),
        )

    def test_valid_png_accepted(self):
        form = self.form_with_file("image.png", PNG_BYTES)
        self.assertTrue(form.is_valid(), form.errors)

    def test_disallowed_extension_rejected(self):
        self.assertIn("attachment", self.form_with_file("script.exe", b"MZ" + b"\x00" * 100).errors)

    def test_fake_extension_rejected(self):
        # Windows executable renamed to .png
        self.assertIn("attachment", self.form_with_file("evil.png", b"MZ\x90\x00" + b"\x00" * 100).errors)

    def test_too_large_rejected(self):
        big = PNG_BYTES + b"\x00" * (2 * 1024 * 1024)
        self.assertIn("attachment", self.form_with_file("big.png", big).errors)

    def test_download_requires_login(self):
        self.client.logout()
        response = self.client.get(reverse("forum:attachment_download", args=[1]))
        self.assertEqual(response.status_code, 302)

    def test_upload_and_download(self):
        topic = self.create_topic()
        self.client.post(
            reverse("forum:topic_detail", args=[topic.pk]),
            {"content": VALID_CONTENT, "attachment": SimpleUploadedFile("photo.png", PNG_BYTES)},
        )
        post = topic.posts.last()
        # Stored under a random name, not the uploaded one
        self.assertRegex(post.attachment.name, r"^attachments/[0-9a-f]{32}\.png$")
        response = self.client.get(reverse("forum:attachment_download", args=[post.pk]))
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response["Content-Disposition"].startswith("attachment;"))
        # Reading streaming_content also closes the file (test client handles it)
        self.assertEqual(b"".join(response.streaming_content), PNG_BYTES)

    def test_download_limit(self):
        post = self.post_with_file(self.create_topic())
        url = reverse("forum:attachment_download", args=[post.pk])
        for _ in range(30):
            response = self.client.get(url)
            self.assertEqual(response.status_code, 200)
            # Reading the file closes it; response.close() would also close the DB connection
            self.assertEqual(b"".join(response.streaming_content), PNG_BYTES)
        response = self.client.get(url)
        self.assertContains(response, "429 - Too many requests", status_code=429)
        self.assertEqual(response.headers["Retry-After"], "60")
        # The limit is counted per user: bob can still download
        self.client.force_login(self.bob)
        response = self.client.get(url)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(b"".join(response.streaming_content), PNG_BYTES)

    def test_file_removed_with_post(self):
        post = self.post_with_file(self.create_topic())
        path = post.attachment.path
        with self.captureOnCommitCallbacks(execute=True):
            self.client.post(reverse("forum:post_delete", args=[post.pk]))
        self.assertFalse(os.path.exists(path))

    def test_replaced_file_removed(self):
        post = self.post_with_file(self.create_topic())
        old_path = post.attachment.path
        new_file = SimpleUploadedFile("new.png", PNG_BYTES)
        with self.captureOnCommitCallbacks(execute=True):
            self.client.post(
                reverse("forum:post_edit", args=[post.pk]),
                {"content": VALID_CONTENT, "attachment": new_file},
            )
        post.refresh_from_db()
        self.assertFalse(os.path.exists(old_path))
        self.assertTrue(os.path.exists(post.attachment.path))


class EditorTests(ForumTestCase):
    def test_editor_assets_on_forms(self):
        topic = self.create_topic()
        for url in [
            reverse("forum:topic_create", args=[self.forum.pk]),
            reverse("forum:topic_detail", args=[topic.pk]),
            reverse("forum:post_edit", args=[topic.posts.get().pk]),
        ]:
            response = self.client.get(url)
            self.assertContains(response, 'data-editor="quill"')
            self.assertContains(response, "forum/js/editor.js")

    def test_editor_not_loaded_elsewhere(self):
        response = self.client.get(reverse("forum:forum_list"))
        self.assertNotContains(response, "quill")
