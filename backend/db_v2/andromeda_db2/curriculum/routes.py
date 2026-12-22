"""Route evaluation over a single release snapshot."""

from collections import defaultdict


def _selection_status(groups, options, selection, compatibility):
    if not isinstance(selection, dict) or selection.keys() - groups.keys():
        return "invalid", "unverified", []
    for group, values in selection.items():
        if (
            not isinstance(values, list)
            or not all(isinstance(value, str) for value in values)
            or len(set(values)) != len(values)
            or set(values) - options[group]
        ):
            return "invalid", "unverified", []
    invalid_count = any(
        len(values) not in range(groups[group]["minimum"], groups[group]["maximum"] + 1)
        for group, values in selection.items()
        if groups[group]["maximum"] is not None
    )
    matched = [
        rule
        for rule in compatibility
        if rule["left_option"] in selection.get(rule["left_group"], ())
        and rule["right_option"] in selection.get(rule["right_group"], ())
    ]
    if any(rule["verdict"] == "exclude" for rule in matched):
        return "incompatible", "known_conflict", matched
    if invalid_count:
        return "incompatible", "unverified", matched
    complete = selection.keys() == groups.keys() and all(
        group["maximum"] is not None for group in groups.values()
    )
    # A permission for one combination supplies local evidence about that pair only.
    return ("locally_compatible" if complete else "unknown", "unverified", matched)


def evaluate_route(edition, requirements, request):
    info = {
        key: edition[key]
        for key in (
            "id",
            "plan_key",
            "cohort",
            "source_key",
            "document_id",
            "document_edition",
            "sha256",
            "origin",
            "coverage",
        )
    }
    groups = {g["group_key"]: g for g in edition["choices"]}
    choices = defaultdict(set)
    elements = {e["locator"]: e for e in edition["elements"]}
    for element in elements.values():
        if element["selectable"]:
            choices[element["group_key"]].add(element["locator"])

    info["choice_groups"] = [
        {
            "key": key,
            "options": sorted(choices[key]),
            "minimum": g["minimum"],
            "maximum": g["maximum"],
        }
        for key, g in groups.items()
    ]
    info["career"] = []
    info["compatibility"] = []
    info["classifications"] = edition.get("classifications", [])
    if request is None:
        info.update(status="program_opportunities", global_compatibility="unverified")
        selection = None
    else:
        scope = {"document": edition["document_id"], "cohort": edition["cohort"]}
        qualifiers = {
            "edition": edition["id"],
            "organization": edition["organization_id"],
            "program": edition["program_id"],
            "source_sha256": edition["sha256"],
        }
        if (
            not isinstance(request, dict)
            or type(request.get("cohort")) is not int
            or any(request.get(k) != v for k, v in scope.items())
            or any(k in request and request[k] != v for k, v in qualifiers.items())
        ):
            return dict(info, status="invalid_scope", global_compatibility="unverified")
        selection = request.get("selection")
        status, global_state, rules = _selection_status(
            groups, choices, selection, edition["compatibility"]
        )
        info.update(
            status=status, global_compatibility=global_state, compatibility=rules
        )
        if status in {"invalid", "incompatible"}:
            return info

    claims = defaultdict(list)
    for claim in edition["claims"]:
        claims[claim["requirement_sequence"]].append(claim)
    for requirement in requirements:
        opportunities = []
        for claim in claims[requirement["sequence"]]:
            element = elements[claim["plan_locator"]]
            applicability = "independent"
            state = "reasoned" if claim["extent"] == "partial" else "contradiction"
            group = element["group_key"]
            if group:
                root = element
                while root["parent_locator"] is not None:
                    root = elements[root["parent_locator"]]
                if (
                    selection is None
                    or group not in selection
                    or not root["selectable"]
                ):
                    applicability, state = "undetermined", "conditional"
                elif root["locator"] not in selection[group]:
                    continue
                elif groups[group]["maximum"] is None:
                    applicability, state = "selected_unverified", "conditional"
                else:
                    applicability = "selected_local"
            opportunities.append(dict(claim, applicability=applicability, state=state))
        info["career"].append(
            {
                "requirement": requirement,
                "grounds": opportunities,
                "state": "no_verified_basis"
                if not opportunities
                else "evidence_available",
            }
        )
    return info
