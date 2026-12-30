import asyncio
import copy
import importlib.util
import os
import sys

spec = importlib.util.spec_from_file_location("decision_candidate", sys.argv[1])
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
r.aioredis = None
r.SHADOW_DEFAULT = "0"

def answer(task, difficulty, **kwargs):
    return dict(task_type=task, task_type_confidence=0.9, difficulty=difficulty,
                reasoning_needed=False, repeated_failure=False, needs_tools=False,
                model_profile=None, model_profile_confidence=0, **kwargs)

async def main():
    real_call, real_parse = r._call_nemotron, r._parse_nemotron_response
    checks = 0
    current = answer("planning", 3.2)
    async def decide(state, questions):
        return current
    r._call_nemotron = decide
    async def no_cache(key): return None
    r._get_cached_decision = no_cache
    r._parse_nemotron_response = lambda result: result
    async def call(messages, sid, alias="deepseek-v4-flash-agent", **kwargs):
        payload = {"model": alias, "messages": copy.deepcopy(messages), "metadata": {"session_id": sid}, **kwargs}
        return await r.proxy_handler_instance.async_pre_call_hook(None, None, payload, "acompletion")
    def expect(response, model, trigger=None):
        nonlocal checks
        assert response["model"] == model, response["metadata"]["decision_router"]
        if trigger:
            assert response["metadata"]["decision_router"]["trigger"] == trigger, response["metadata"]["decision_router"]
        checks += 1
    def user(text):
        return {"role": "user", "content": text}
    msgs = [user("Plan the architecture")]
    expect(await call(msgs,"cycles"), "deepseek-v4-flash-high","initial")
    current = answer("simple_code_edit", 0.5)
    for i in range(8):
        msgs += [{"role":"assistant","content":"","tool_calls":[{"id":f"x{i}","type":"function","function":{"name":"read","arguments":"{}"}}]},
                 {"role":"tool","tool_call_id":f"x{i}","content":"file contents"}]
        response = await call(msgs,"cycles")
        expect(response, "deepseek-v4-flash-high" if i<7 else "qwen4-35b-a3b-opencode", "tool_flow_keep" if i<7 else "periodic_stage")
    expect(await call(msgs,"cycles"), "qwen4-35b-a3b-opencode","tool_flow_keep")
    current = answer("image_recognition", .4)
    for alias in ("deepseek-v4-flash-agent","qwen4-35b-a3b-agent"):
        expect(await call(msgs[:1],alias,alias), "qwen4-35b-a3b-instruct")
        image = {"role":"user","content":[{"type":"text","text":"What color is shown?"},{"type":"image_url","image_url":{"url":"data:image/png;base64,AA=="}}]}
        response = await call([msgs[0],{"role":"assistant","content":"OK"},image],alias,alias,max_completion_tokens=131072)
        expect(response,"qwen4-35b-a3b-instruct","new_image")
        assert response["max_tokens"] == response["max_completion_tokens"] == 32768
        response = await call([msgs[0],{"role":"assistant","content":"OK"},image,{"role":"assistant","content":"red"},user("New task")],alias,alias)
        assert response["metadata"]["decision_router"]["fresh_image"] is False
    expect(await call([user("use deepseek-v4-flash")],"explicit"), "deepseek-v4-flash","explicit_model")
    expect(await call([user("ordinary")],"direct","qwen4-35b-a3b-instruct"), "qwen4-35b-a3b-instruct")
    for i in range(2):
        resp = await call([user("small task")],"failures")
        await r.proxy_handler_instance.async_post_call_failure_hook(resp, RuntimeError("unavailable"), None)
    resp = await call([user("small task")],"failures")
    expect(resp,"deepseek-v4-flash-high","repeated_failure")
    await r.proxy_handler_instance.async_post_call_success_hook(resp,None,{})
    resp = await call([user("new task")],"failures")
    assert resp["metadata"]["decision_router"]["failure_count"] == 0
    resp = await call([user("visual task")],"context")
    await r.proxy_handler_instance.async_post_call_failure_hook(resp, RuntimeError("context length exceeded"), None)
    expect(await call([user("visual task")],"context"),"deepseek-v4-flash-high","context_recovery")
    expect(await call([user("normal")],"video"),"qwen4-35b-a3b-instruct")
    video = {"role":"user","content":[{"type":"video_url","video_url":{"url":"data:video/mp4;base64,AA=="}}]}
    expect(await call([user("use deepseek-v4-flash"),video],"video"),"qwen4-35b-a3b-instruct","goal_change")
    real_qwen = r._qwen_input_tokens
    async def large(data): return 195000
    r._qwen_input_tokens = large
    assert (await r._context_target({}, "qwen4-35b-a3b-opencode", False, True))[0] == "deepseek-v4-flash-high"
    assert (await r._context_target({}, "qwen4-35b-a3b-opencode", False))[0] == "qwen4-35b-a3b-opencode"
    async def oversized(data): return 231000
    r._qwen_input_tokens = oversized
    try:
        await r._context_target({}, "qwen4-35b-a3b-opencode", True)
    except r.HTTPException as e:
        assert e.status_code == 400 and "context length" in e.detail
    else:
        raise AssertionError("video context guard")
    r._qwen_input_tokens = real_qwen
    assert r.NEMOTRON_TIMEOUT == 5.0
    assert len(r._build_questions("deepseek")) == len(r._build_questions("qwen")) == 4
    try:
        real_parse({"answers": {}})
    except ValueError:
        pass
    else:
        raise AssertionError("missing classifier answers accepted")
    current = answer("simple_code_edit", 0.5)
    stage_msgs = [user("Inspect and update one file")]
    expect(await call(stage_msgs, "debounce"), "qwen4-35b-a3b-opencode", "initial")
    for i in range(7):
        stage_msgs += [{"role":"assistant","content":"","tool_calls":[{"id":f"d{i}","type":"function","function":{"name":"read" if i%2==0 else "edit","arguments":"{}"}}]},
                       {"role":"tool","tool_call_id":f"d{i}","content":"completed"}]
        resp = await call(stage_msgs,"debounce")
        expect(resp, "qwen4-35b-a3b-opencode", "tool_stage_change" if i==3 else "tool_flow_keep")
    async def unavailable(state, questions):
        raise r.httpx.ReadTimeout("mock deadline")
    r._call_nemotron = unavailable
    stage_msgs += [{"role":"assistant","content":"done"},user("Continue with a related task")]
    resp = await call(stage_msgs,"debounce")
    expect(resp,"qwen4-35b-a3b-opencode","goal_change")
    rec=resp["metadata"]["decision_router"]
    assert rec["reason"]=="nemotron_failure_keep" and rec["decision_error_type"]=="ReadTimeout" and rec["decision_question_count"]==4,rec
    r._call_nemotron = decide
    r._parse_nemotron_response = lambda result: result
    resp=await call([user("Another visual task")],"context-ds")
    await r.proxy_handler_instance.async_post_call_failure_hook(resp, RuntimeError("context length exceeded"),None)
    resp=await call([user("Another visual task")],"context-ds")
    expect(resp,"deepseek-v4-flash-high","context_recovery")
    await r.proxy_handler_instance.async_post_call_failure_hook(resp, RuntimeError("context length exceeded"),None)
    try:
        await call([user("Another visual task")],"context-ds")
    except r.HTTPException as error:
        assert error.status_code==400 and "context length" in error.detail
    else:
        raise AssertionError("identical DeepSeek context retry not stopped")
    for name, prompt in [
        ("read", "Read a known file and locate its existing validation function. Do not edit."),
        ("edit", "Perform one approved local edit in a known file and run its focused test."),
        ("vision", "Read the letters shown in the attached UI screenshot."),
        ("debug", "Diagnose a complex intermittent regression with unknown root cause spanning multiple modules."),
    ]:
        result = real_parse(await real_call(f"Latest user request: {prompt}\nFresh image: {name == 'vision'}", r._build_questions("deepseek")))
        print(name, result["task_type"], round(result["difficulty"],2), r._select_target("deepseek",result))
    print(f"{checks} route assertions plus context, output and failure assertions passed")

asyncio.run(main())
