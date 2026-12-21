"""Доказательства UI из одноразового локального Artifactory, не из имитатора."""
import base64
import http.client
import os
import re
import sys
import time
from pathlib import Path
from urllib.parse import urlparse

from playwright.sync_api import TimeoutError as PlaywrightTimeout
from playwright.sync_api import sync_playwright

BASE = os.environ.get("ART_ROUTER_URL", "http://127.0.0.1:8082").rstrip("/")
address = urlparse(BASE)
if address.scheme != "http" or address.hostname not in ("localhost", "127.0.0.1"):
    raise SystemExit("UI-тест разрешён только на отдельном локальном учебном стенде")
OUT = Path(os.environ.get("LIVE_EVIDENCE", "evidence/live")) / "ui"
REPO = "myapp-local"
PASS = os.environ["ART_PASSWORD"]


def ready(*groups, timeout=5):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        for group in groups:
            for node in group.all():
                if node.is_visible() and node.is_enabled():
                    return node
        time.sleep(0.25)
    raise RuntimeError("Ожидаемый элемент интерфейса не появился")


def button(page, pattern, timeout=5):
    r = re.compile(pattern, re.I)
    return ready(page.get_by_role("button", name=r), page.get_by_role("link", name=r),
                 page.get_by_text(r), timeout=timeout)


def nav(page, pattern, timeout=5):
    r = re.compile(pattern, re.I)
    return ready(page.get_by_role("link", name=r), page.get_by_role("button", name=r),
                 page.get_by_text(r), page.locator("[title]").filter(has_text=r), timeout=timeout)


def is_shown(locator):
    return any(node.is_visible() for node in locator.all())


def ui_login(page):
    page.goto(BASE + "/ui/", wait_until="domcontentloaded", timeout=35000)
    user = ready(page.get_by_role("textbox", name=re.compile("user.?name", re.I)),
                 page.locator('input[autocomplete=username], input[name=username], input[placeholder*="sername"], input[id*="username"]'),
                 page.locator('input[type=text],input[type=email]'),
                 timeout=25)
    user.fill("admin")
    passwd = ready(page.locator("input[type=password]"), timeout=6)
    passwd.fill(PASS)
    button(page, r"^(Log in|Login|Sign in)$").click()
    for _ in range(10):
        page.wait_for_timeout(650)
        # На одноразовом стенде не принимаем лицензии и не создаём внешние аккаунты.
        patterns = [r"^Get Started$", r"^Skip$", r"^Skip for now$", r"^Finish$", r"^Close$"]
        for pattern in patterns:
            q = page.get_by_role("button", name=re.compile(pattern, re.I))
            if is_shown(q):
                try:
                    ready(q, timeout=2).click(timeout=1500)
                    break
                except (RuntimeError, PlaywrightTimeout):
                    continue
        if not is_shown(page.locator("input[type=password]")):
            if re.search(r"/(dashboard|artifactory|welcome|administration)",page.url):
                return
    if is_shown(page.locator("input[type=password]")):
        raise RuntimeError("Вход в UI не подтверждён: осталась форма пароля")


def shot(page, name, require):
    # Не сохраняем скриншоты форм входа. На скрине должен быть ожидаемый объект.
    if is_shown(page.locator("input[type=password]")):
        raise RuntimeError("Скриншот формы с паролем не сохраняется")
    if not require():
        raise RuntimeError("На экране нет ожидаемого объекта")
    OUT.mkdir(parents=True, exist_ok=True)
    page.screenshot(path=str(OUT / (name + ".png")), animations="disabled")
    print("Сохранён снимок интерфейса:",name)


def repositories(page):
    print("UI stage: open local repository administration", flush=True)
    page.goto(BASE + "/ui/admin/repositories/local", wait_until="commit", timeout=25000)
    button(page,r"^(Add Repositor(y|ies)|Create a Repository)$",timeout=12)


def diagnose_picker(page):
    # No field values, full HTML, screenshots, hrefs, frame URLs, or user text.
    print("UI picker diagnostic: frame count", len(page.frames), flush=True)
    js = r"""() => {
      const shown = el => {
        const rect = el.getBoundingClientRect();
        const style = getComputedStyle(el);
        return rect.width > 0 && rect.height > 0 && style.visibility !== 'hidden';
      };
      const token = /^(Generic|Select Package Type|Search by package type|Package Type|Repository Key|Create\s+Local\s+Repository|Cancel|Close|Local)$/i;
      const clean = s => (s || '').replace(/\s+/g,' ').trim();
      const info = el => ({
        tag: el.tagName,
        role: el.getAttribute('role'),
        modal: el.getAttribute('aria-modal'),
        classes: [...el.classList].filter(x=>/^[a-zA-Z0-9_-]{1,60}$/.test(x)).slice(0,8),
        labels: [el.getAttribute('aria-label'),el.getAttribute('title'),el.getAttribute('placeholder'),
                 el.getAttribute('alt'),el.innerText].map(clean).filter(x=>token.test(x)),
        disabled: !!el.disabled || el.getAttribute('aria-disabled') === 'true',
        visible: shown(el)
      });
      const named = [...document.querySelectorAll('body *')].filter(el =>
         [el.getAttribute('aria-label'),el.getAttribute('title'),el.getAttribute('placeholder'),
          el.getAttribute('alt'), el.childElementCount < 3 ? el.innerText : ''].map(clean).some(x=>token.test(x))
      );
      return {
        candidates: named.filter(shown).slice(0,40).map(el=>{
          let chain=[]; for(let p=el;p&&chain.length<6;p=p.parentElement) chain.push(info(p));
          return chain;
        }),
        dialogs: [...document.querySelectorAll('dialog,[role=dialog],[aria-modal=true]')]
          .filter(shown).slice(0,12).map(root=>({
             shell: info(root),
             controls: [...root.querySelectorAll('button,[role=button],[role=option],[role=menuitem],input,img')]
                        .filter(shown).slice(0,35).map(info)
          }))
      };
    }"""
    for index, frame in enumerate(page.frames):
        try:
            print("UI picker diagnostic frame", index, frame.evaluate(js), flush=True)
        except Exception as err:
            print("UI picker diagnostic frame unavailable", index, type(err).__name__, flush=True)


def package_tile_state(tiles, label):
    exact = [tile for tile in tiles.all() if tile.is_visible()
             and " ".join(tile.inner_text(timeout=1200).split()).casefold() == label.casefold()]
    if not exact:
        return "not-observed"
    if len(exact) != 1:
        return "ambiguous"
    tile = exact[0]
    disabled = (not tile.is_enabled() or tile.get_attribute("aria-disabled") == "true"
                or "is-disabled" in (tile.get_attribute("class") or "").split())
    return "disabled" if disabled else "enabled"


def remote_url_field(page, timeout=10):
    # JFrog documents the mandatory external "URL" field on Basic.
    # Require its own accessible label, or one exact visible label with one
    # nearby textbox. Do not select by input order, placeholder alone, or a hidden form.
    label = re.compile(r"^\s*\*?\s*(?:Remote\s+)?URL\s*\*?\s*$", re.I)
    text_types = 'input:not([type]),input[type="text"],input[type="url"]'
    editable = page.locator(text_types).filter(visible=True)
    direct = page.get_by_label(label).or_(page.get_by_role("textbox", name=label)).and_(editable)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        named = direct.all()
        if len(named) == 1 and named[0].is_enabled() and named[0].is_editable():
            return named[0]
        if not named:
            labels = page.get_by_text(label, exact=True).filter(visible=True).all()
            if len(labels) == 1:
                group = labels[0]
                for _ in range(3):
                    group = group.locator("xpath=..")
                    candidates = group.locator(text_types).filter(visible=True).all()
                    if candidates:
                        if len(candidates) == 1 and candidates[0].is_enabled() and candidates[0].is_editable():
                            return candidates[0]
                        break
        time.sleep(0.05)
    raise RuntimeError("Expected one editable input associated with the visible Remote URL label")


def select_native_virtual_member(page, member):
    # A native multiple select is safe only when it is itself explicitly
    # labelled as the selected repositories, not when it is the source list.
    label = re.compile(r"^\s*Selected Repositories\s*\*?\s*$", re.I)
    controls = page.get_by_label(label).and_(page.locator("select[multiple]")).filter(visible=True).all()
    if len(controls) != 1 or not controls[0].is_enabled():
        return False
    control = controls[0]
    matches = [o for o in control.locator("option").all() if o.inner_text(timeout=1200).strip() == member]
    if len(matches) != 1 or not matches[0].is_enabled():
        return False
    control.select_option(label=member)
    return control.evaluate("(el) => Array.from(el.selectedOptions, opt => opt.text.trim())") == [member]


def select_transfer_virtual_member(page, member):
    # The documented Available → Selected workflow. Require explicitly named,
    # distinct lists and a single accessible one-item move control.
    source = page.get_by_role("listbox", name=re.compile(r"^Available Repositories$", re.I)).filter(visible=True).all()
    dest = page.get_by_role("listbox", name=re.compile(r"^Selected Repositories$", re.I)).filter(visible=True).all()
    if len(source) != 1 or len(dest) != 1:
        return False
    source, dest = source[0], dest[0]
    items = source.get_by_role("option", name=member, exact=True).all()
    if len(items) != 1 or not items[0].is_enabled():
        return False
    moves = page.get_by_role("button", name=re.compile(r"^(?:Add Selected|Move (?:Selected )?Right|[>→›])$", re.I)).filter(visible=True).all()
    if len(moves) != 1:
        return False
    items[0].click(timeout=4000)
    if items[0].get_attribute("aria-selected") != "true" or not moves[0].is_enabled():
        return False
    moves[0].click(timeout=4000)
    included = dest.get_by_role("option", name=member, exact=True)
    ready(included, timeout=5)
    return included.count() == 1 and dest.get_by_role("option").count() == 1 and source.get_by_role("option", name=member, exact=True).count() == 0


def single_jf_move_signal(labels, icons):
    values = [value.strip().casefold() for value in labels + icons if value]
    if any(re.search(r"(?:\ball\b|double|d-arrow|left|remove|back|[»«‹←<])", value) for value in values):
        return False
    return any(re.fullmatch(r"(?:add selected|move (?:selected )?right|[>→›]|(?:[a-z0-9]+[-_])*(?:arrow|chevron)[-_]right)", value)
               for value in values)


def select_observed_jf_transfer_member(page, member):
    # Scoped to the exact live-observed JF transfer checkbox and Vue panes.
    checkbox_css = "label.el-checkbox.jf-transfer__checkbox"
    item = re.compile(r"^\s*" + re.escape(member) + r"\s*$")
    rows = page.locator(checkbox_css).filter(has_text=item, visible=True).all()
    if len(rows) != 1:
        return False
    row = rows[0]
    checkbox = row.locator("input[type=checkbox]")
    scroller = row.locator("xpath=ancestor::div[contains(concat(' ',normalize-space(@class),' '),' vue-recycle-scroller__item-wrapper ')][1]")
    if checkbox.count() != 1 or scroller.count() != 1:
        return False
    scope = scroller
    for _ in range(8):
        scope = scope.locator("xpath=..")
        panes = scope.locator("div.vue-recycle-scroller__item-wrapper").locator("xpath=..").filter(visible=True).all()
        if len(panes) != 2:
            if len(panes) > 2:
                return False
            continue
        boxes = [pane.bounding_box() for pane in panes]
        if not all(boxes):
            continue
        index = 0 if boxes[0]["x"] < boxes[1]["x"] else 1
        left, right = panes[index], panes[1-index]
        lb, rb = boxes[index], boxes[1-index]
        if left.locator(checkbox_css).filter(has_text=item, visible=True).count() != 1 or right.locator(checkbox_css).count() != 0:
            return False
        candidates = []
        for button in scope.locator("button").filter(visible=True).all():
            bb = button.bounding_box()
            if not bb or not lb["x"]+lb["width"]/2 < bb["x"]+bb["width"]/2 < rb["x"]+rb["width"]/2:
                continue
            labels, icons = button.evaluate(r"""el => [
              [el.innerText, el.getAttribute('aria-label'), el.getAttribute('title')],
              [...el.querySelectorAll('svg,i,span,use')].slice(0,20).flatMap(n => [
                ...n.classList, (n.getAttribute('href') || n.getAttribute('xlink:href') || '').split('#').pop()
              ]).filter(token => /^[a-z0-9_-]{1,60}$/i.test(token))
            ]""")
            if single_jf_move_signal(labels, icons):
                candidates.append(button)
        if len(candidates) != 1:
            continue
        print("OSS Virtual exact JF transfer panes and single right-arrow verified", flush=True)
        if not checkbox.is_checked():
            row.click(timeout=4000)
        if not checkbox.is_checked() or not candidates[0].is_enabled():
            return False
        candidates[0].click(timeout=4000)
        selected = right.locator(checkbox_css).filter(has_text=item, visible=True)
        ready(selected, timeout=6)
        return selected.count() == 1 and right.locator(checkbox_css).count() == 1 and left.locator(checkbox_css).filter(has_text=item, visible=True).count() == 0
    return False


def describe_virtual_member_controls(page, member):
    # Only the matching public repository name, known labels, tag/role,
    # safe CSS tokens, and names (not values) of nearby data attributes.
    info = page.evaluate(r"""(member) => {
        const visible = el => !!(el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden');
        const norm = s => (s || '').replace(/\s+/g,' ').trim();
        const allowed = /^(?:Available Repositories|Selected Repositories|Included Repositories|Repositories|Add(?: (?:Selected|Repository))?|Remove(?: Selected)?|Move(?: Selected)? (?:Right|Left)|[<>→←›‹])$/i;
        const safe = s => allowed.test(norm(s)) ? norm(s) : '';
        const describe = el => ({
          tag: el.tagName, role: /^[a-z-]{1,30}$/.test(el.getAttribute('role') || '') ? el.getAttribute('role') : '',
          classes: [...el.classList].filter(x => /^[a-z0-9_-]{1,45}$/i.test(x)).slice(0,6),
          title: safe(el.getAttribute('title')), ariaLabel: safe(el.getAttribute('aria-label')),
          disabled: !!el.disabled || el.getAttribute('aria-disabled') === 'true',
          dataNames: el.getAttributeNames().filter(x => /^data-[a-z0-9_-]{1,36}$/i.test(x)).slice(0,5)
        });
        const matching = [...document.querySelectorAll('span,label,li,td,option,button,[role=option],[role=checkbox]')]
          .filter(el => visible(el) && norm(el.textContent) === member).slice(0,2);
        return matching.map(el => {
          const chain = [];
          for (let p = el; p && chain.length < 8; p = p.parentElement) {
            chain.push({node:describe(p), controls:[...p.querySelectorAll('button,select,[role=listbox],[role=checkbox]')]
                       .filter(visible).slice(0,4).map(describe)});
          }
          return chain;
        });
      }""", member)
    print("OSS Virtual exact member structure:", info, flush=True)


def new_repo(page, key, kind="Local", package="Generic", upstream=None, observe_only=False, inspect_virtual=False, virtual_member=None):
    if key and not observe_only and is_shown(page.get_by_text(key, exact=True)):
        return
    print("UI stage: repository creation control", flush=True)
    button(page, r"^(Add Repositor(y|ies)|Create a Repository)$").click(timeout=8000)

    search = page.get_by_placeholder(re.compile(r"search by package type", re.I))
    chooser = page.get_by_text("Select Package Type", exact=True)
    descriptions = {
        "Local": "Upload and resolve your own packages",
        "Remote": "Proxy and cache packages hosted remotely",
        "Virtual": "Access multiple repositories within a single URL",
    }
    menu_description = page.get_by_text(descriptions[kind], exact=True)
    menu_entry = page.get_by_role("menuitem", name=re.compile(rf"^{kind}(?:\s|$)", re.I))
    try:
        ready(chooser, search, menu_description, menu_entry, timeout=8)
    except RuntimeError as err:
        raise RuntimeError("Create did not show a repository menu or package chooser") from err
    if not (is_shown(chooser) or is_shown(search)):
        ready(menu_description, menu_entry, timeout=3).click(timeout=8000)
        print(f"UI stage: activated {kind} item from create menu", flush=True)
    try:
        ready(chooser, search, timeout=12)
    except RuntimeError as err:
        raise RuntimeError("Create menu selection did not open package chooser") from err
    print("UI stage: package chooser open; selecting " + package, flush=True)
    package_label = re.compile(rf"^{re.escape(package)}$", re.I)
    key_label = re.compile(r"Repository Key", re.I)
    key_input = page.get_by_role("textbox", name=key_label).or_(
        page.locator('input[name*=repoKey], input[id*=repoKey], input[placeholder*="Repository Key"]')
    )
    label = page.locator("label").filter(has_text=key_label)
    text_input = 'input:not([type="hidden"]):not([type="search"]):not([readonly]):not([disabled])'
    field_near_label = page.get_by_text(re.compile(r"^\s*Repository Key\s*\*?\s*$", re.I)).locator(
        'xpath=ancestor::div[.//input[not(@type="hidden") and not(@type="search") and not(@readonly) and not(@disabled)]][1]'
    ).locator(text_input)
    key_fields = (
        page.get_by_label(key_label),
        key_input,
        label.locator('xpath=..').locator(text_input),
        field_near_label,
    )
    # The form may appear underneath an active package dialog. Choose the
    # package in that dialog before interacting with the background form.
    # Verified in OSS #12: the active selector is an Element UI modal,
    # whose enabled package tiles are native buttons with rendered labels.
    dialog = page.locator('div.el-dialog[role="dialog"][aria-modal="true"]').filter(
        has=page.locator('h2.el-dialog__title').filter(has_text=re.compile(r"^\s*Select Package Type\s*$", re.I))
    ).filter(visible=True)
    if observe_only:
        if not is_shown(dialog) or dialog.count() != 1:
            return "not-observed"
        tiles = dialog.locator("button.pkg-container").filter(visible=True)
        for _ in range(24):
            state = package_tile_state(tiles, package)
            if state != "not-observed":
                return state
            time.sleep(0.25)
        return "not-observed"
    if is_shown(dialog):
        if dialog.count() != 1:
            raise RuntimeError("Expected exactly one visible package picker")
        tiles = dialog.locator("button.pkg-container:not(.is-disabled):not([disabled])").filter(visible=True)
        chooser_search = dialog.get_by_placeholder(re.compile(r"^Search by package type$", re.I))
        if is_shown(chooser_search):
            chooser_search.fill(package, timeout=6000)
        until = time.monotonic() + 10
        matches = []
        while time.monotonic() < until:
            matches = [tile for tile in tiles.all()
                       if package_label.fullmatch(" ".join(tile.inner_text(timeout=1500).split()))]
            if len(matches) == 1:
                break
            time.sleep(0.25)
        if len(matches) != 1:
            diagnose_picker(page)
            raise RuntimeError("Expected one enabled package tile with the requested rendered label")
        print("UI stage: activating verified enabled package tile", flush=True)
        matches[0].click(timeout=6500)
        dialog.wait_for(state="hidden", timeout=7000)
    elif is_shown(search):
        diagnose_picker(page)
        raise RuntimeError("Package search is visible outside the verified modal structure")
    if inspect_virtual:
        # Only known labels and button metadata. Never print field values or page HTML.
        for label in ("Available Repositories", "Selected Repositories", "maven-central"):
            print(f"OSS Virtual editor label {label}: {is_shown(page.get_by_text(label, exact=True))}", flush=True)
        controls = page.locator("button").filter(visible=True)
        for control in controls.all():
            classes = (control.get_attribute("class") or "").split()
            icons = control.locator('[class*="arrow"]').count()
            title = control.get_attribute("title") or control.get_attribute("aria-label") or ""
            text = " ".join(control.inner_text(timeout=1200).split())
            known_name = re.fullmatch(r"(?:Add|Remove|Move|Select)(?: (?:Selected|All|Right|Left))?|[<>→←›‹]", title or text, re.I)
            if icons or any("transfer" in item.lower() for item in classes) or known_name:
                safe_classes = [item for item in classes if re.fullmatch(r"[a-zA-Z0-9_-]{1,60}", item)][:5]
                print("OSS Virtual editor move control:", safe_classes, known_name.group(0) if known_name else "",
                      f"arrow_children={icons}; enabled={control.is_enabled()}", flush=True)
        return
    if virtual_member is not None:
        describe_virtual_member_controls(page, virtual_member)
    print("UI stage: repository key field", flush=True)
    field = ready(*key_fields, timeout=16)
    field.fill(key)
    print("UI stage: repository key filled", flush=True)
    if field.input_value() != key:
        raise RuntimeError("Repository key was not retained by the form")
    field.press("Tab", timeout=4000)  # Commit any validation that runs on blur.
    if upstream is not None:
        print("UI stage: look for Remote URL", flush=True)
        url_field = remote_url_field(page)
        print("UI stage: visible Remote URL association verified", flush=True)
        url_field.fill(upstream)
        if url_field.input_value() != upstream:
            raise RuntimeError("Remote URL was not retained by the form")
        url_field.press("Tab", timeout=4000)
        if url_field.input_value().rstrip("/") != upstream.rstrip("/"):
            raise RuntimeError("Remote URL changed after validation; form not submitted")
        print(f"UI stage: exact public Remote URL retained after blur: {upstream}", flush=True)
    if virtual_member is not None:
        if not select_observed_jf_transfer_member(page, virtual_member):
            raise RuntimeError("Virtual member not proven; Save not clicked")
        print(f"OSS Virtual confirmed selected member: {virtual_member}", flush=True)
    print("UI stage: submit repository form", flush=True)
    submit_candidates = page.get_by_role(
        "button", name=re.compile(rf"^(?:Create\s+{kind}\s+Repository|Save\s*(?:&|and)\s*Finish)$", re.I)
    ).filter(visible=True)
    submit = ready(submit_candidates, timeout=10)
    if submit_candidates.count() != 1:
        raise RuntimeError("Expected one visible repository form submit control")
    try:
        # Trial verifies the pointer can reach the control, without submitting.
        submit.click(trial=True, timeout=3000)
    except PlaywrightTimeout as err:
        message = str(err)
        reason = next((token for token in ("intercepts pointer events", "not stable", "not visible", "not enabled")
                       if token in message), "pointer actionability timeout")
        print("UI submit trial:", reason, flush=True)
        if not submit.is_visible() or not submit.is_enabled() or field.input_value() != key or is_shown(dialog) or is_shown(search):
            raise RuntimeError("Repository form submit is not visible and enabled") from err
        submit.press("Enter", timeout=5000)
    else:
        submit.click(timeout=6500)
    print("UI stage: repository submit activated; verifying listing", flush=True)
    ready(page.get_by_text(key,exact=True),timeout=15)


def versions(page):
    try:
        nav(page,r"^Application$",timeout=3).click()
    except RuntimeError:
        pass
    try:
        nav(page,r"^Artifacts$",timeout=5).click()
    except RuntimeError:
        page.goto(BASE+"/ui/repos/tree/General",wait_until="domcontentloaded")
    folder=ready(page.get_by_role("treeitem",name=re.compile(r"^myapp-local")),
                 page.get_by_text(REPO,exact=True),timeout=20)
    folder.click()
    ready(page.get_by_text("myapp",exact=True),timeout=5).click()
    ready(page.get_by_text("1.0.0",exact=True),timeout=10)
    ready(page.get_by_text("1.0.1",exact=True),timeout=5)
    shot(page,"11-версии",lambda:is_shown(page.get_by_text("1.0.1",exact=True)))
    ready(page.get_by_text("1.0.0",exact=True),timeout=6).click()
    ready(page.get_by_text("myapp-1.0.0.tar.gz",exact=True),timeout=6).click()
    ready(page.get_by_text(re.compile("checksum|sha-256",re.I)),timeout=9)
    shot(page,"08-контрольные-суммы",lambda:is_shown(page.get_by_text(re.compile("checksum|sha-256",re.I))))


def pro_repo_checkpoint(phase):
    # Same disposable loopback installation and admin; never follow redirects,
    # and emit fixed labels only, not response text, credentials, or headers.
    if os.environ.get("ART_LAB_DISPOSABLE") != "1":
        return True
    conn = http.client.HTTPConnection(address.hostname, address.port or 80, timeout=8)
    code, kind = 0, "transport-error"
    try:
        secret = base64.b64encode(f"admin:{PASS}".encode()).decode("ascii")
        conn.request("GET", "/artifactory/api/repositories", headers={"Authorization": "Basic " + secret})
        response = conn.getresponse()
        code = response.status
        kind = "ok" if code == 200 else "unclassified"
        if code != 200:
            hint = response.read(4096).decode("utf-8", "replace").casefold()
            for pattern, category in (
                (r"license|subscription|artifactory pro", "license-mentioned"),
                (r"account.{0,24}locked|temporarily.{0,24}locked|too many.{0,35}login", "account-lock-mentioned"),
                (r"permission denied|not enough permissions|insufficient permissions|does not have permissions", "permission-denied"),
                (r"invalid credentials|bad credentials|authentication failed", "credentials-rejected"),
                (r"onboarding|initial setup|setup wizard", "setup-mentioned"),
                (r"access.{0,25}unavailable|service unavailable|not ready", "service-not-ready"),
            ):
                if re.search(pattern, hint):
                    kind = category
                    break
    except (OSError, http.client.HTTPException):
        pass
    finally:
        conn.close()
    print(f"Pro phase {phase}: HTTP {code:03d}; class={kind}", flush=True)
    return code == 200


def main():
    mode=sys.argv[1]
    with sync_playwright() as pw:
        browser=pw.chromium.launch()
        page=browser.new_page(viewport={"width":1450,"height":920},locale="en-US")
        try:
            ui_login(page)
            if mode == "basic-setup":
                try:
                    shot(page,"03-главный-экран",lambda:is_shown(page.get_by_text(re.compile("artifactory|application|administration",re.I))))
                except RuntimeError as err:
                    print("Снимок #3 не получен:",err)
                repositories(page)
                new_repo(page,REPO)
                shot(page,"04-репозиторий",lambda:is_shown(page.get_by_text(REPO,exact=True)))
            elif mode == "basic-artifacts":
                versions(page)
            elif mode == "pro-setup":
                if not pro_repo_checkpoint("after-ui-login"):
                    return
                repositories(page)
                for key in ("myapp-dev-local","myapp-prod-local"):
                    try:
                        new_repo(page,key)
                    except (RuntimeError,PlaywrightTimeout) as err:
                        print("Репозиторий не подтверждён:",key,type(err).__name__)
                        repositories(page)
                    if not pro_repo_checkpoint("after-" + key):
                        return
                remote_ready = False
                try:
                    repositories(page)
                    new_repo(page, "maven-central", kind="Remote", package="Maven",
                             upstream="https://repo1.maven.org/maven2")
                    remote_ready = True
                    print("OSS Maven Remote maven-central: confirmed in UI", flush=True)
                except (RuntimeError, PlaywrightTimeout) as err:
                    print("OSS Maven Remote maven-central: not confirmed", type(err).__name__, flush=True)
                if not pro_repo_checkpoint("after-maven-remote") or not remote_ready:
                    return
                try:
                    repositories(page)
                    new_repo(page, "myapp-all", kind="Virtual", package="Maven", virtual_member="maven-central")
                    print("OSS Maven Virtual myapp-all: confirmed in UI", flush=True)
                except (RuntimeError, PlaywrightTimeout) as err:
                    print("OSS Virtual creation: not confirmed", type(err).__name__, flush=True)
                pro_repo_checkpoint("after-maven-virtual-form")
            else:
                raise RuntimeError("Неизвестный режим")
        except (RuntimeError,PlaywrightTimeout) as err:
            # Ни HTML, ни необработанные исключения с заполненными полями не публикуются.
            print("Действие через UI не подтверждено:", mode, type(err).__name__)
            if isinstance(err, RuntimeError):
                print("UI verification:", str(err).splitlines()[0][:160])
            print("Заголовок экрана:",page.title())
            print("UI field labels:", ", ".join(page.locator("label").all_text_contents())[:450])
            print("Видимые кнопки:",", ".join(x[:55] for x in page.get_by_role("button").all_text_contents() if x.strip())[:400])
            raise SystemExit(1)
        finally:
            browser.close()


if __name__=="__main__":
    main()
