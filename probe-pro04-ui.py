#!/usr/bin/env python3
"""Read-only entitlement probe, for an already-initialized disposable OSS lab."""
import base64
import importlib.util
import os
import secrets
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import build_opener, ProxyHandler, HTTPRedirectHandler, Request
import re
import sys
import time
from urllib.parse import urlparse

from playwright.sync_api import Error as BrowserError, TimeoutError as BrowserTimeout
from playwright.sync_api import sync_playwright

base = os.environ.get("ART_ROUTER_URL", "http://127.0.0.1:8082").rstrip("/")
url = urlparse(base)
if (os.environ.get("ART_LAB_DISPOSABLE") != "1" or url.scheme != "http"
        or url.hostname not in {"127.0.0.1", "localhost"}
        or url.username or url.password or url.path or url.query or url.fragment):
    sys.exit("Use only an authorized disposable loopback Artifactory lab.")
if not os.environ.get("ART_PASSWORD"):
    sys.exit("Set the configured disposable admin password without logging it.")


def exact(label):
    return re.compile(r"^\s*" + re.escape(label) + r"\s*$", re.I)


def candidates(page, label, roles):
    for role in roles:
        for node in page.get_by_role(role, name=exact(label)).all():
            if node.is_visible():
                yield role, node


def observe(page, label, roles, seconds=5):
    deadline = time.monotonic() + seconds
    found = []
    while time.monotonic() < deadline:
        found = list(candidates(page, label, roles))
        if found:
            break
        page.wait_for_timeout(200)
    if not found:
        print(f"{label}: absent among visible roles {','.join(roles)}", flush=True)
        return None
    enabled = [(role, node) for role, node in found if node.is_enabled()]
    print(f"{label}: roles={','.join(role for role, _ in found)} visible={len(found)} enabled={len(enabled)}", flush=True)
    return enabled[0][1] if enabled else None


def activate(node, label):
    try:
        # Probe pointer actionability first, so fallback does not repeat a click.
        node.click(trial=True, timeout=3000)
    except BrowserTimeout as err:
        if not node.is_visible() or not node.is_enabled():
            raise err
        print(f"{label}: pointer preflight timed out; using standard Enter activation", flush=True)
        node.press("Enter", timeout=7000)
    else:
        node.click(timeout=7000)


def license_indicator(page):
    # Return only a constant classification, never page content.
    terms = re.compile(r"requires (?:an? )?(?:Artifactory )?Pro|upgrade (?:your|to)|license required|not available in (?:this|the) edition", re.I)
    return any(node.is_visible() for node in page.get_by_text(terms).all())


def require(page, labels, roles, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        for label in labels:
            found = [n for _, n in candidates(page, label, roles) if n.is_enabled()]
            if len(found) == 1:
                return found[0]
        page.wait_for_timeout(200)
    raise RuntimeError("Required unique supported control not available: " + "/".join(labels))


def field(page, names, selectors=()):
    for name in names:
        accessible = page.get_by_label(name, exact=True).filter(visible=True)
        if accessible.count() == 1 and accessible.is_editable():
            return accessible
        # Element UI sometimes renders a visual label without a for association.
        local = page.locator("label").filter(has_text=exact(name)).locator("xpath=..").locator(
            'input:not([type="hidden"]):not([readonly]):not([disabled])'
        ).filter(visible=True)
        if local.count() == 1 and local.is_editable():
            return local
    for selector in selectors:
        cand = page.locator(selector).filter(visible=True)
        if cand.count() == 1 and cand.is_editable():
            return cand
    raise RuntimeError("Field not uniquely identified by its form label: " + "/".join(names))


def permitted(page):
    if license_indicator(page):
        raise RuntimeError("Visible license or edition restriction in normal UI; stopped.")


def normal_click(page, labels, roles=("button", "link", "tab", "menuitem", "treeitem")):
    permitted(page)
    activate(require(page, labels, roles), labels[0])
    page.wait_for_timeout(500)
    permitted(page)


def fill_user(page, password):
    normal_click(page, ("Users",))
    if page.get_by_text("developer", exact=True).filter(visible=True).count():
        raise RuntimeError("Existing developer account; refusing to alter it.")
    normal_click(page, ("New User", "Create User"))
    field(page, ("User Name", "Username", "Name")).fill("developer", timeout=6000)
    field(page, ("Email", "Email Address"), ('input[type="email"]',)).fill("dev@example.com", timeout=6000)
    field(page, ("Password", "New Password")).fill(password, timeout=6000)
    confirm = page.locator('input[type="password"]').filter(visible=True)
    if confirm.count() == 2:
        confirm.nth(1).fill(password, timeout=6000)
    admin_controls = [
        control
        for label in ("Admin", "Administrator", "Admin Privileges", "Administer Platform")
        for control in page.get_by_role("checkbox", name=label, exact=True).filter(visible=True).all()
    ]
    if len(admin_controls) != 1 or admin_controls[0].is_checked():
        raise RuntimeError("Could not verify developer would be a non-admin; refusing to save.")
    normal_click(page, ("Create User", "Save & Finish", "Save", "Create"), ("button",))
    page.get_by_text("developer", exact=True).filter(visible=True).first.wait_for(timeout=10000)
    print("UI persisted non-admin developer listing", flush=True)


def choose_only(page, item, heading):
    # This is the documented Available -> Selected control. Do not select all.
    rail = page.get_by_text(heading, exact=True).filter(visible=True)
    if rail.count() != 1:
        raise RuntimeError("Missing selected-items confirmation: " + heading)
    source = page.get_by_text(item, exact=True).filter(visible=True)
    if source.count() != 1:
        raise RuntimeError("Requested item not uniquely visible: " + item)
    activate(source, item)
    selected = rail.locator("xpath=..").get_by_text(item, exact=True).filter(visible=True)
    if selected.count() == 0:
        normal_click(page, ("Add selected", "Add Selected", "Add", ">"), ("button",))
    selected.first.wait_for(timeout=6000)


def permission(page, password):
    # Reuse the earlier verified normal UI repository creation only (no screenshot).
    source = Path(__file__).with_name("live-ui.py")
    spec = importlib.util.spec_from_file_location("repo_ui", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.ui_login(page)
    module.repositories(page)
    original_button = module.button

    class CreateControl:
        def __init__(self, locator):
            self.locator = locator

        def click(self, **_):
            activate(self.locator, "Create a Repository")

    def basic_button(target, pattern, timeout=5):
        node = original_button(target, pattern, timeout=timeout)
        if "Create a Repository" in pattern:
            return CreateControl(node)
        return node

    module.button = basic_button
    module.new_repo(page, "myapp-local")
    print("Known Basic repository setup verified myapp-local", flush=True)
    normal_click(page, ("Administration",))
    normal_click(page, ("User Management",))
    fill_user(page, password)
    normal_click(page, ("Permissions",))
    normal_click(page, ("New Permission", "Create Permission"), ("button",))
    field(page, ("Name", "Permission Name")).fill("myapp-dev", timeout=6000)
    normal_click(page, ("Repositories",))
    choose_only(page, "myapp-local", "Selected Repositories")
    normal_click(page, ("Users",))
    # Do not mutate group grants. Set exact UI permissions only.
    row = page.get_by_role("row").filter(has=page.get_by_text("developer", exact=True)).filter(visible=True)
    if row.count() == 0:
        choose_only(page, "developer", "Selected Users")
        row = page.get_by_role("row").filter(has=page.get_by_text("developer", exact=True)).filter(visible=True)
    if row.count() != 1:
        raise RuntimeError("No unique developer permission row; refusing to save.")
    boxes = {"Read": True, "Deploy/Cache": True, "Delete/Overwrite": False}
    for label, desired in boxes.items():
        checkbox = row.get_by_role("checkbox", name=label, exact=True).filter(visible=True)
        if checkbox.count() != 1 or not checkbox.is_enabled():
            raise RuntimeError("Cannot verify scoped checkbox: " + label)
        checkbox.set_checked(desired, timeout=6000)
        if checkbox.is_checked() != desired:
            raise RuntimeError("Checkbox did not retain the intended least-privilege value: " + label)
    normal_click(page, ("Create", "Save & Finish", "Save"), ("button",))
    page.get_by_text("myapp-dev", exact=True).filter(visible=True).first.wait_for(timeout=10000)
    print("UI persisted myapp-dev permission listing", flush=True)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def functional_test(password):
    opener = build_opener(ProxyHandler({}), NoRedirect())
    target = base + "/artifactory/myapp-local/developer-test/test.txt"
    data = b"test\n"

    def request(method, user, secret, body=None):
        token = base64.b64encode((user + ":" + secret).encode()).decode("ascii")
        req = Request(target, data=body, method=method, headers={"Authorization": "Basic " + token})
        try:
            with opener.open(req, timeout=12) as res:
                return res.status, (res.read(100) if method == "GET" else b"")
        except HTTPError as exc:
            return exc.code, b""

    if request("GET", "developer", password)[0] != 404:
        raise RuntimeError("Disposable fixture path not demonstrably empty")
    put, _ = request("PUT", "developer", password, data)
    print(f"developer upload: HTTP {put}", flush=True)
    if put != 201:
        raise RuntimeError("Developer upload not verified")
    try:
        delete, _ = request("DELETE", "developer", password)
        print(f"developer delete: HTTP {delete}", flush=True)
        get, readback = request("GET", "developer", password)
        print(f"developer read after denied delete: HTTP {get}; same bytes={readback == data}", flush=True)
        if (delete, get, readback) != (403, 200, data):
            raise RuntimeError("Least-privilege behavior not verified")
    finally:
        clean, _ = request("DELETE", "admin", os.environ["ART_PASSWORD"])
        print(f"admin cleanup of test artifact: HTTP {clean}", flush=True)
        if clean not in {204, 404}:
            raise RuntimeError("Admin fixture cleanup not verified")
    print("Pro04 verified: deploy allowed, delete forbidden, same artifact still readable.", flush=True)


def main():
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        page = browser.new_page(locale="en-US")
        try:
            if "--provision" in sys.argv[1:]:
                password = "Aa9!" + secrets.token_hex(24)
                if os.environ.get("GITHUB_ACTIONS") == "true":
                    print("::add-mask::" + password, flush=True)
                permission(page, password)
                functional_test(password)
                return 0

            page.goto(base + "/ui/", wait_until="domcontentloaded", timeout=35000)
            user = page.get_by_role("textbox", name=re.compile("user.?name", re.I)).or_(
                page.locator('input[autocomplete="username"],input[name="username"],input[id*="username"]')
            ).filter(visible=True).first
            user.fill("admin", timeout=12000)
            page.locator('input[type="password"]').filter(visible=True).first.fill(os.environ["ART_PASSWORD"], timeout=8000)
            login = page.get_by_role("button", name=re.compile(r"^\s*(Log in|Login|Sign in)\s*$", re.I))
            login.click(timeout=8000)
            # Do not dismiss or advance any license or first-run wizard.
            admin = observe(page, "Administration", ("tab", "link", "button"), seconds=15)
            if admin is None:
                print("Authenticated administration navigation not established; no entitlement conclusion.")
                return 3
            if (urlparse(page.url).hostname not in {"127.0.0.1", "localhost"}
                    or page.locator('input[type="password"]').filter(visible=True).count()):
                print("Unexpected login state; no entitlement conclusion.")
                return 3
            activate(admin, "Administration")

            nav_roles = ("link", "button", "menuitem", "tab", "treeitem")
            permissions = observe(page, "Permissions", nav_roles, seconds=2)
            if permissions is None:
                management = observe(page, "User Management", nav_roles, seconds=5)
                if management is None:
                    print("User-management navigation not established; no entitlement conclusion.")
                    return 4
                activate(management, "User Management")
                permissions = observe(page, "Permissions", nav_roles, seconds=8)
            if permissions is None:
                print(f"Permissions view not accessible; visible edition message={license_indicator(page)}")
                return 4
            activate(permissions, "Permissions")

            create = observe(page, "New Permission", ("button", "link", "menuitem"), seconds=10)
            if create is None:
                alternative = observe(page, "Create Permission", ("button", "link", "menuitem"), seconds=2)
                if alternative is None:
                    print(f"Permission creation control not operable; visible edition message={license_indicator(page)}")
                    return 5
                create = alternative
            activate(create, "Permission form")  # Open only; no fields filled, no save clicked.
            page.wait_for_timeout(600)
            # Fixed whitelist; print only matching labels, control kinds, states.
            seen = page.evaluate(r"""() => {
              const known = /^(new permission|create permission|repositories|resources|users|groups|principals|read|deploy\s*\/\s*cache|delete\s*\/\s*overwrite|save|save & finish|create|cancel|name|permission name|next|selected repositories|available repositories)$/i;
              const out = [];
              for (const e of document.querySelectorAll('button,a,input,label,h1,h2,h3,[role=tab],[role=checkbox]')) {
                if (!e.getClientRects().length || getComputedStyle(e).visibility === 'hidden') continue;
                const keys = [e.getAttribute('aria-label'),e.getAttribute('placeholder'), e.innerText];
                const clean = keys.map(k => (k || '').replace(/\s+/g,' ').trim()).find(k=>known.test(k));
                if (!clean) continue;
                out.push(clean + ':' + (e.getAttribute('role') || e.tagName.toLowerCase()) + ':' +
                  ((e.disabled || e.getAttribute('aria-disabled') === 'true') ? 'disabled' : 'enabled'));
              }
              return [...new Set(out)].slice(0,30);
            }""")
            print("Unsaved form controls:", ", ".join(seen) or "none confirmed")
            print(f"Visible edition message={license_indicator(page)}; save was not attempted.")
            return 0 if seen and not license_indicator(page) else 6
        except RuntimeError as err:
            print("Supported UI or functional verification stopped:", str(err))
            if license_indicator(page):
                print("Visible edition restriction; no other creation route attempted.")
            return 8
        except BrowserTimeout:
            print("Timed out during normal navigation; no edition conclusion from timeout.")
            return 7
        except BrowserError:
            print("Browser action could not be established; detailed call log withheld.")
            return 9
        finally:
            browser.close()


if __name__ == "__main__":
    sys.exit(main())
