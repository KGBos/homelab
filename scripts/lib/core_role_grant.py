"""Validate an owner-issued grant; callers must protect and consume its file."""
import datetime
import re


def validate(grant, action, target, now):
    fields = {'host', 'action', 'target', 'not_before', 'not_after', 'approval_reference'}
    if not isinstance(grant, dict) or set(grant) != fields:
        raise ValueError('invalid grant fields')
    if grant['host'] != 'core' or grant['action'] != action or grant['target'] != target:
        raise ValueError('grant does not match operation')
    reference = grant['approval_reference']
    if not isinstance(reference, str) or not re.fullmatch(r'[A-Za-z0-9:/._#-]{1,200}', reference):
        raise ValueError('invalid approval reference')
    if now.tzinfo is None or now.utcoffset() is None:
        raise ValueError('current time has no timezone')
    try:
        start = datetime.datetime.fromisoformat(grant['not_before'].replace('Z', '+00:00'))
        end = datetime.datetime.fromisoformat(grant['not_after'].replace('Z', '+00:00'))
        if start.tzinfo is None or end.tzinfo is None or not start <= now <= end or start >= end:
            raise ValueError('grant is outside its window')
    except (AttributeError, TypeError, OverflowError):
        raise ValueError('invalid grant window') from None
