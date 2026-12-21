"""Доказательства UI из одноразового локального Artifactory, не из имитатора."""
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


def new_repo(page, key, kind="Local", package="Generic", upstream=None):
    if is_shown(page.get_by_text(key, exact=True)):
        return
    print("UI stage: repository creation control",flush=True)
    button(page, r"^(Add Repositor(y|ies)|Create a Repository)$").click()
    print("UI stage: select kind or direct package picker",flush=True)
    package_label = re.compile(rf"^{package}$", re.I)
    # On a type-specific empty page "Create a Repository" may open the package
    # picker directly; on the all-repositories page first choose the repo kind.
    candidate_package = page.get_by_text(package_label, exact=True)
    try:
        ready(candidate_package, timeout=3)
    except RuntimeError:
        button(page, rf"^(?:Create )?{kind}( Repository)?$").click()

    print("UI stage: select package",flush=True)
    button(page, rf"^{package}$",timeout=10).click()
    print("UI stage: repository key field",flush=True)
    field = ready(page.get_by_role("textbox",name=re.compile("repository key",re.I)),
                  page.locator('input[name*=repoKey], input[placeholder*="Repository Key"]'),
                  page.get_by_role("textbox").filter(visible=True),timeout=10)
    field.fill(key)
    if upstream is not None:
        ready(page.get_by_role("textbox", name=re.compile(r"^URL", re.I)),
              page.locator('input[type=url],input[name=url],input[placeholder*="http"]'),timeout=10).fill(upstream)
    button(page,r"^(Save\s*(?:&|and)\s*Finish|Create( Local| Remote| Virtual)? Repository|Create a Repository|Save|Create)$",timeout=8).click()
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
                repositories(page)
                for key in ("myapp-dev-local","myapp-prod-local"):
                    try:
                        new_repo(page,key)
                    except (RuntimeError,PlaywrightTimeout) as err:
                        print("Репозиторий не подтверждён:",key,type(err).__name__)
                        repositories(page)
            else:
                raise RuntimeError("Неизвестный режим")
        except (RuntimeError,PlaywrightTimeout) as err:
            # Ни HTML, ни необработанные исключения с заполненными полями не публикуются.
            print("Действие через UI не подтверждено:",mode,type(err).__name__)
            print("Заголовок экрана:",page.title())
            print("Видимые кнопки:",", ".join(x[:55] for x in page.get_by_role("button").all_text_contents() if x.strip())[:400])
            raise SystemExit(1)
        finally:
            browser.close()


if __name__=="__main__":
    main()
