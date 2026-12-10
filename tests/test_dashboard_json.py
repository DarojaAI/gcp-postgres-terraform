"""Pin the dashboard_json shape so it matches what the Monitoring API stores.

The API adds plotType/targetAxis defaults to every dataset and drops zero
values (xPos/yPos = 0); a config that differs shows a perpetual in-place diff.
"""
import pathlib
import re

SRC = (pathlib.Path(__file__).resolve().parent.parent / "terraform/postgres_module.tf").read_text()


def dashboard_block():
    start = SRC.index('resource "google_monitoring_dashboard" "postgres"')
    end = SRC.index('resource "google_monitoring_alert_policy"', start)
    return SRC[start:end]


def test_every_dataset_has_api_defaults():
    block = dashboard_block()
    n = len(re.findall(r"dataSets\s*=\s*\[", block))
    assert n >= 2
    assert len(re.findall(r'plotType\s*=\s*"LINE"', block)) == n
    assert len(re.findall(r'targetAxis\s*=\s*"Y1"', block)) == n


def test_no_zero_layout_fields():
    assert not re.findall(r"\b(xPos|yPos|width|height)\s*=\s*0\b", dashboard_block())


def test_no_api_computed_fields():
    block = dashboard_block()
    assert not re.search(r"^\s*(etag|name)\s*=", block, re.M)
