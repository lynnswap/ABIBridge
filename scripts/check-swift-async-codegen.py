#!/usr/bin/env python3
"""Record async entry, context, completion, and executor ABI evidence."""

import json
from pathlib import Path
import re
import subprocess


def run(*arguments):
    return subprocess.check_output(arguments, text=True)


def parameters(declaration):
    return declaration.split('"(', 1)[1].rsplit(')', 1)[0].split(', ')


def async_completions(ir):
    # Swift loads the parent continuation from the second field of the async
    # context header. Calls into a callee can also be musttail and use swiftself.
    local = r'%[-.\w]+'
    resume_slot = rf'^  ({local}) = getelementptr inbounds (?:nuw )?<{{ ptr, ptr }}>, ptr {local}, i32 0, i32 1$'
    load = rf'^  ({local}) = load ptr, ptr ({local}),'
    authenticate = rf'^  ({local}) = (?:ptrtoint ptr|call i64 @llvm\.ptrauth\.auth\(i64|inttoptr i64) ({local})(?=[ ,)]|$)'
    tail_call = rf'^  (musttail call swifttailcc void ({local})\(.*)$'
    completions = []
    for body in re.findall(r'^define [^\n]*\{\n(.*?)^}', ir, re.M | re.S):
        slots = set(re.findall(resume_slot, body, re.M))
        resumes = {result for result, source in re.findall(load, body, re.M) if source in slots}
        for result, source in re.findall(authenticate, body, re.M):
            if source in resumes:
                resumes.add(result)
        completions.extend(call for call, callee in re.findall(tail_call, body, re.M) if callee in resumes)
    return completions


def main():
    root = Path(__file__).resolve().parent.parent
    output = root / '.build/swift-async-codegen'
    reports = []
    output.mkdir(parents=True, exist_ok=True)
    virtual_source = output / 'virtual.swift'
    virtual_source.write_text('open class AsyncHookClass {\n    public init() {}\n    @inline(never) open nonisolated(nonsending) func value(_ input: Int64) async -> Int64 {\n        await Task.yield()\n        return input + 1\n    }\n}\n@inline(never) public nonisolated(nonsending) func call(_ object: AsyncHookClass, _ input: Int64) async -> Int64 {\n    await object.value(input)\n}\n')
    counts = {'asyncImmediate': 4, 'asyncConcurrent': 4, 'asyncCaller': 5,
              'asyncMainActor': 2, 'asyncUntyped': 4, 'asyncTyped': 4,
              'asyncBothIndirect': 6, 'asyncFloatingError': 4, 'asyncMany': 21}
    for target, sdk_name, bits in [
        ('arm64-apple-macos15.4', 'macosx', 64),
        ('arm64e-apple-ios18.4', 'iphoneos', 64),
        ('arm64_32-apple-watchos11.4', 'watchos', 32),
    ]:
        directory = output / target
        directory.mkdir(parents=True, exist_ok=True)
        sdk = run('xcrun', '--sdk', sdk_name, '--show-sdk-path').strip()
        common = ['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library', '-Onone',
                  '-target', target, '-sdk', sdk]
        provider = [*common, '-whole-module-optimization', '-enable-library-evolution',
                    '-module-name', 'ManagedSwiftFixtures',
                    str(root / 'Tests/ManagedSwiftFixtures/Errors.swift'),
                    str(root / 'Tests/ManagedSwiftFixtures/Async.swift'),
                    str(root / 'Tests/ManagedSwiftFixtures/RuntimeValues.swift')]
        run(*provider, '-emit-module', '-emit-module-path', str(directory / 'ManagedSwiftFixtures.swiftmodule'))
        provider_ir = directory / 'provider.ll'
        run(*provider, '-emit-ir', '-o', str(provider_ir))
        adapter_ir = directory / 'adapters.ll'
        run(*common, '-module-name', 'AsyncAdapterProbe', '-I', str(directory), '-emit-ir',
            str(root / 'Tests/ManagedSwiftAdapters/AsyncAdapters.swift'), '-o', str(adapter_ir))
        text = provider_ir.read_text()
        caller = adapter_ir.read_text()
        declarations, context_sizes = {}, {}
        for name, count in counts.items():
            lines = [line for line in caller.splitlines()
                     if line.startswith('declare swifttailcc') and name in line and 'Fixtures' in line]
            if len(lines) != 1 or 'swiftasync' not in lines[0] or len(parameters(lines[0])) != count:
                raise RuntimeError(f'{target}: re-evaluate async signature for {name}: {lines}')
            declarations[name] = lines[0]
            descriptors = [line for line in text.splitlines()
                           if line.startswith('@') and name in line and 'Tu" = ' in line and 'async_func_pointer' in line]
            if len(descriptors) != 1:
                raise RuntimeError(f'{target}: missing async descriptor for {name}')
            size = re.search(r', i32 (\d+) }>', descriptors[0])
            if not size or int(size[1]) < 2 * bits // 8:
                raise RuntimeError(f'{target}: invalid async context size: {descriptors[0]}')
            context_sizes[name] = int(size[1])
        word = f'i{bits}'
        for name in ['asyncImmediate', 'asyncCaller']:
            if parameters(declarations[name])[1:3] != [word, word]:
                raise RuntimeError(f'{target}: caller-isolation prefix changed for {name}')
        indirect = parameters(declarations['asyncBothIndirect'])
        if 'swiftasync' in indirect[0] or 'sret' in indirect[0] or 'swiftasync' not in indirect[1] or indirect[-1] != 'ptr':
            raise RuntimeError(f'{target}: async indirect result/error parameters changed')
        returns = async_completions(text)
        for call in returns:
            if 'swifterror' in call.split():
                raise RuntimeError(f'{target}: async completion must not use the synchronous error register: {call}')
        error_completions = [call for call in returns if 'swiftself' in call.split()]
        if not any(f'swiftself inttoptr ({word} 1 to ptr)' in call for call in error_completions):
            raise RuntimeError(f'{target}: missing typed-error completion indicator')
        if not all(name in caller for name in ['swift_task_alloc', 'swift_task_dealloc']):
            raise RuntimeError(f'{target}: missing task-context allocation evidence')
        if 'arm64e' in target and not all(name in text for name in ['llvm.ptrauth.sign', 'llvm.ptrauth.auth']):
            raise RuntimeError(f'{target}: missing authenticated async-context evidence')
        virtual_ir = directory / 'virtual.ll'
        run(*common, '-module-name', 'AsyncHookProbe', str(virtual_source), '-emit-ir', '-o', str(virtual_ir))
        virtual = virtual_ir.read_text()
        metadata = next(line for line in virtual.splitlines() if 'ClassCMf" = ' in line)
        descriptor = next(line for line in virtual.splitlines() if 'ClassCMn" = ' in line)
        method = next(match for match in re.finditer(r'%swift.method_descriptor \{ i32 (-?\d+),[^}]+\}', descriptor)
                      if '5value' in match[0])
        flags = int(method[1]) & 0xffffffff
        if flags & 0x50 != 0x50 or '5value' not in metadata or 'Tu' not in metadata:
            raise RuntimeError(f'{target}: async method slots must contain async function descriptors')
        if 'arm64e' in target:
            signed = next(line for line in virtual.splitlines() if '5value' in line and 'Tu.ptrauth" = ' in line)
            if 'i32 2, i64 ptrtoint' not in signed or f'i64 {flags >> 16} }}' not in signed:
                raise RuntimeError(f'{target}: async method descriptor data authentication changed')
        reports.append({'target': target, 'declarations': declarations,
                        'contextSizes': context_sizes, 'errorCompletions': error_completions[:8],
                        'asyncVirtualFlags': flags, 'asyncVirtualMetadata': metadata})
    report = {'compiler': run('xcrun', 'swiftc', '--version').strip(),
              'runtimeTested': False, 'targets': reports}
    (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
