"""Small sample application for Artifactory packaging and release checks."""

from pathlib import Path


def main() -> None:
    version_file = Path(__file__).with_name("VERSION")
    version = version_file.read_text(encoding="utf-8").strip() if version_file.is_file() else "dev"
    print(f"myapp, version {version}")


if __name__ == "__main__":
    main()
