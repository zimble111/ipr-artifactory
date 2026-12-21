#!/usr/bin/env python3
"""Read-only entitlement probe, for an already-initialized disposable OSS lab."""
import os
import re
import sys
import time
from urllib.parse import urlparse

from playwright.sync_api import TimeoutError as BrowserTimeout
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


def main():
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        page = browser.new_page(locale="en-US")
        try:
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
        except BrowserTimeout:
            print("Timed out during normal navigation; no edition conclusion from timeout.")
            return 7
        finally:
            browser.close()


if __name__ == "__main__":
    sys.exit(main())
