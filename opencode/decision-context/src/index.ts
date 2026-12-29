import fs from "node:fs"
import { createHash } from "node:crypto"
import { Plugin } from "@opencode/plugin"

const LOG_PATH = "/tmp/opencode/opencode-context-log.jsonl"
const SELECTION_LOG_PATH = "/tmp/opencode/opencode-context-selection.jsonl"
const NEMOTRON_URL = "http://192.168.0.130:11434/v1/systemone"
const NEMOTRON_MODEL = "nemotron-decision-8b"
const NEMOTRON_TIMEOUT_MS = 2000
const CB_FAILURE_LIMIT = 3
const CB_OPEN_MS = 60000
const MAX_SELECTED_SKILLS = 5
const MAX_SELECTED_NAMESPACES = 3
const MAX_CACHE_ENTRIES = 1000

type SkillCandidate = { id: string; name: string; description: string; block: string }
type NamespaceCandidate = { name: string; description: string; block: string }
type Selection = {
  skills: string[]
  namespaces: string[]
  source: string
  latencyMs?: number
}

const selectionCache = new Map<string, Selection>()
const cbState = { failures: 0, openUntil: 0 }

function hashText(text: string): string {
  return createHash("sha256").update(text).digest("hex").slice(0, 16)
}

function sanitizeUserRequest(text: string): string {
  let s = text.replace(/```[\s\S]*?```/g, " [code block omitted] ")
  s = s.replace(/\s+/g, " ").trim()
  return s.slice(0, 1500)
}

function extractLatestUserText(messages: any[]): string {
  if (!Array.isArray(messages)) return ""
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i]
    if (m && m.role === "user") {
      const parts = Array.isArray(m.content) ? m.content : []
      const texts = parts
        .filter((p: any) => p && p.type === "text" && typeof p.text === "string")
        .map((p: any) => p.text)
      return texts.join("\n")
    }
  }
  return ""
}

function extractSkills(text: string): SkillCandidate[] {
  const blockMatch = text.match(/<available_skills>([\s\S]*?)<\/available_skills>/)
  if (!blockMatch) return []
  const block = blockMatch[1]
  const skillBlocks = block.match(/<skill>[\s\S]*?<\/skill>/g) || []
  const skills: SkillCandidate[] = []
  for (const sb of skillBlocks) {
    const idMatch = sb.match(/<id>([^<]*)<\/id>/)
    const nameMatch = sb.match(/<name>([^<]*)<\/name>/)
    const descMatch = sb.match(/<description>([\s\S]*?)<\/description>/)
    if (!idMatch || !nameMatch) continue
    const id = idMatch[1].trim()
    const name = nameMatch[1].trim()
    const description = descMatch ? descMatch[1].trim() : ""
    skills.push({ id, name, description, block: sb })
  }
  return skills
}

function extractNamespaces(text: string): NamespaceCandidate[] {
  const nsStart = text.indexOf("## Namespaces")
  const mcpStart = text.indexOf("<mcp_instructions>")
  if (nsStart === -1 || mcpStart === -1 || mcpStart <= nsStart) return []
  const section = text.slice(nsStart, mcpStart)
  const lines = section.split("\n")
  const namespaces: NamespaceCandidate[] = []
  let current: NamespaceCandidate | null = null
  for (const line of lines) {
    const m = line.match(/^- ([a-zA-Z0-9_-]+)(.*)$/)
    if (m) {
      if (current) namespaces.push(current)
      const name = m[1]
      const desc = m[2].trim()
      current = { name, description: desc, block: line }
    } else if (current) {
      current.block += "\n" + line
    }
  }
  if (current) namespaces.push(current)
  return namespaces
}

function extractMcpInstructions(text: string): Map<string, string> {
  const blockMatch = text.match(/<mcp_instructions>([\s\S]*?)<\/mcp_instructions>/)
  const map = new Map<string, string>()
  if (!blockMatch) return map
  const block = blockMatch[1]
  const serverBlocks = block.match(/<server name="([^"]+)">[\s\S]*?<\/server>/g) || []
  for (const sb of serverBlocks) {
    const nameMatch = sb.match(/<server name="([^"]+)">/)
    if (nameMatch) map.set(nameMatch[1], sb)
  }
  return map
}

async function callNemotron(state: string, questions: Record<string, any>): Promise<any> {
  const controller = new AbortController()
  const timeout = setTimeout(() => controller.abort(), NEMOTRON_TIMEOUT_MS)
  try {
    const response = await fetch(NEMOTRON_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ model: NEMOTRON_MODEL, state, questions }),
      signal: controller.signal,
    })
    if (!response.ok) throw new Error(`Nemotron HTTP ${response.status}`)
    return await response.json()
  } finally {
    clearTimeout(timeout)
  }
}

function isCircuitOpen(): boolean {
  return Date.now() < cbState.openUntil
}

function recordFailure(): void {
  cbState.failures += 1
  if (cbState.failures >= CB_FAILURE_LIMIT) {
    cbState.openUntil = Date.now() + CB_OPEN_MS
    cbState.failures = 0
  }
}

function recordSuccess(): void {
  cbState.failures = 0
}

function hasKeyword(text: string, keyword: string): boolean {
  if (keyword.includes(" ")) return text.includes(keyword)
  const escaped = keyword.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
  return new RegExp(`\\b${escaped}\\b`, "i").test(text)
}

function isBlenderRequest(lower: string): boolean {
  const markers = [
    "blender",
    "bpy",
    "blend",
    "3d",
    "mesh",
    "rig",
    "armature",
    "sculpt",
    "geometry nodes",
    "hair",
    "cloth",
    "weather",
    "npr",
    "pbr",
    "retopology",
    "uv",
    "shapekey",
    "facial",
    "hardsurface",
    "time of day",
    "sky",
  ]
  return markers.some((k) => hasKeyword(lower, k))
}

function selectCandidateSkills(userRequest: string, skills: SkillCandidate[]): SkillCandidate[] {
  const lower = userRequest.toLowerCase()
  const skillIds = new Set(skills.map((s) => s.id))
  const selected = new Set<string>()

  for (const s of skills) {
    if (hasKeyword(lower, s.name.toLowerCase())) selected.add(s.id)
  }

  const blenderRules: Array<{ keywords: string[]; skills: string[] }> = [
    { keywords: ["blender"], skills: ["blender-core"] },
    { keywords: ["animation", "keyframe", "nla", "mocap", "bvh", "mixamo"], skills: ["blender-animation"] },
    { keywords: ["rig", "rigging", "armature", "skinning", "weights"], skills: ["blender-character-rigging"] },
    { keywords: ["cloth", "clothing", "garment", "outfit"], skills: ["blender-clothing"] },
    { keywords: ["render", "rendering", "cycles", "eevee", "workbench"], skills: ["blender-rendering"] },
    { keywords: ["texture", "texturing"], skills: ["blender-texturing"] },
    { keywords: ["bake", "baking", "normal map", "ao", "curvature"], skills: ["blender-texture-baking"] },
    { keywords: ["sculpt", "sculpting", "remesh", "dyntopo", "multires"], skills: ["blender-sculpting"] },
    { keywords: ["geometry nodes", "geometry-nodes", "scatter", "procedural"], skills: ["blender-geometry-nodes"] },
    { keywords: ["hair", "fur", "groom", "beard", "eyebrow"], skills: ["blender-hair-grooming"] },
    { keywords: ["weather", "rain", "snow", "storm", "lightning", "fog"], skills: ["blender-weather-fx"] },
    { keywords: ["video", "sequencer", "motion tracking", "vfx"], skills: ["blender-video-editing"] },
    { keywords: ["npr", "toon", "cel", "anime", "cartoon", "outline"], skills: ["blender-stylized-npr"] },
    { keywords: ["pbr", "material", "bsdf", "orm", "albedo"], skills: ["blender-pbr-materials"] },
    { keywords: ["lighting", "lookdev", "hdri", "camera"], skills: ["blender-lighting-lookdev"] },
    { keywords: ["export", "glb", "gltf", "fbx", "usd", "roblox", "unity", "unreal"], skills: ["blender-export-pipelines"] },
    { keywords: ["retopology", "retopo", "uv", "unwrap", "udim"], skills: ["blender-retopology-uv"] },
    { keywords: ["scene", "collection", "asset library", "catalog"], skills: ["blender-scene-setup"] },
    { keywords: ["simulation", "physics", "rigid body", "mantaflow", "fluid"], skills: ["blender-simulation"] },
    { keywords: ["addon", "add-on", "extension", "manifest"], skills: ["blender-addon-development"] },
    { keywords: ["asset", "qa", "review gate", "z-fighting"], skills: ["blender-asset-qa"] },
    { keywords: ["environment", "terrain", "landscape", "biome", "dungeon"], skills: ["blender-environment-kits"] },
    { keywords: ["optimization", "lod", "decimation", "budget", "draw call"], skills: ["blender-game-optimization"] },
    { keywords: ["pipeline", "batch", "render farm", "ci"], skills: ["blender-pipeline-automation"] },
    { keywords: ["workflow", "recipe", "playbook"], skills: ["blender-workflow-recipes"] },
    { keywords: ["shapekey", "shape key", "facial", "arkit", "viseme"], skills: ["blender-facial-shapekeys"] },
    { keywords: ["hardsurface", "hard surface", "prop", "weapon", "vehicle"], skills: ["blender-hardsurface-modeling"] },
    { keywords: ["time of day", "sky", "sun", "dawn", "sunset", "night"], skills: ["blender-time-of-day"] },
    { keywords: ["core", "bpy", "blend"], skills: ["blender-core"] },
  ]
  const otherRules: Array<{ keywords: string[]; skills: string[] }> = [
    { keywords: ["context7", "library", "api", "framework", "sdk", "documentation"], skills: ["context7:context7-mcp"] },
    { keywords: ["craft anything", "craft-anything", "craft"], skills: ["craft-anything"] },
    { keywords: ["opencode"], skills: ["OpenCode"] },
    { keywords: ["playwright", "browser automation"], skills: ["playwright", "playwright-cli"] },
    { keywords: ["reverse engineer", "rea", "reverse-engineering"], skills: ["reverse-engineer-anything"] },
    { keywords: ["create skill", "skill creator", "skill-creator", "install skill", "skill installer", "skill-installer"], skills: ["skill-creator", "skill-installer"] },
    { keywords: ["spreadsheet", "xlsx", "csv", "excel"], skills: ["spreadsheet"] },
    { keywords: ["threejs", "three.js"], skills: ["threejs-fundamentals"] },
    { keywords: ["web design", "frontend", "ui component", "game ui", "design guidelines"], skills: ["web-design-guidelines", "design-taste-frontend", "game-ui-frontend"] },
    { keywords: ["writing", "prose", "writing guidelines", "writing-guidelines"], skills: ["writing-guidelines"] },
    { keywords: ["web game", "html game", "javascript game"], skills: ["develop-web-game"] },
    { keywords: ["playtest", "game playtest"], skills: ["game-playtest"] },
    { keywords: ["game ui", "game hud", "game menu"], skills: ["game-ui-frontend"] },
    { keywords: ["comfyui", "comfyui prompt", "stable diffusion", "flux", "sdxl", "wan"], skills: ["comfyui-prompt-engineer"] },
    { keywords: ["report issue", "opencode issue", "bug report"], skills: ["Report"] },
  ]

  const rules = isBlenderRequest(lower) ? [...blenderRules, ...otherRules] : otherRules
  for (const rule of rules) {
    if (rule.keywords.some((k) => hasKeyword(lower, k))) {
      for (const s of rule.skills) {
        if (skillIds.has(s)) selected.add(s)
      }
    }
  }

  selected.add("find-skills")
  if (Array.from(selected).some((id) => id.startsWith("blender-"))) {
    selected.add("blender-core")
  }

  const candidates = skills.filter((s) => selected.has(s.id))
  return candidates.slice(0, 10)
}

function selectCandidateNamespaces(userRequest: string, namespaces: NamespaceCandidate[]): NamespaceCandidate[] {
  const lower = userRequest.toLowerCase()
  const nsNames = new Set(namespaces.map((n) => n.name))
  const selected = new Set<string>()

  for (const n of namespaces) {
    if (hasKeyword(lower, n.name.toLowerCase())) selected.add(n.name)
  }

  const rules: Array<{ keywords: string[]; namespaces: string[] }> = [
    { keywords: ["context7", "library", "docs", "api", "framework", "sdk"], namespaces: ["context7"] },
    { keywords: ["playwright", "browser"], namespaces: ["playwright-browser"] },
    { keywords: ["rea", "reverse engineer"], namespaces: ["rea"] },
    { keywords: ["sequential", "reasoning", "think"], namespaces: ["sequential-thinking"] },
    { keywords: ["shadcn", "frontend", "ui component"], namespaces: ["shadcn"] },
    { keywords: ["automation", "cron", "schedule"], namespaces: ["automation"] },
    { keywords: ["opencode", "session", "worktree"], namespaces: ["opencode"] },
    { keywords: ["blender"], namespaces: ["blender"] },
    { keywords: ["craft anything", "craft-anything", "craft"], namespaces: ["craft-anything"] },
    { keywords: ["godot"], namespaces: ["godot"] },
    { keywords: ["comfyui"], namespaces: ["comfyui"] },
    { keywords: ["superpowers"], namespaces: ["superpowers"] },
    { keywords: ["chrome devtools", "cdp"], namespaces: ["chrome-devtools"] },
  ]

  for (const rule of rules) {
    if (rule.keywords.some((k) => hasKeyword(lower, k))) {
      for (const n of rule.namespaces) {
        if (nsNames.has(n)) selected.add(n)
      }
    }
  }

  const candidates = namespaces.filter((n) => selected.has(n.name))
  return candidates.slice(0, 5)
}

function mandatorySkillsForRequest(userRequest: string, skills: SkillCandidate[]): Set<string> {
  const lower = userRequest.toLowerCase()
  const skillIds = new Set(skills.map((s) => s.id))
  const mandatory = new Set<string>()

  for (const s of skills) {
    if (hasKeyword(lower, s.name.toLowerCase())) mandatory.add(s.id)
  }

  const blenderRules: Array<{ keywords: string[]; skills: string[] }> = [
    { keywords: ["blender"], skills: ["blender-core"] },
    { keywords: ["animation", "keyframe", "nla", "mocap", "bvh", "mixamo"], skills: ["blender-animation"] },
    { keywords: ["rig", "rigging", "armature", "skinning", "weights"], skills: ["blender-character-rigging"] },
    { keywords: ["cloth", "clothing", "garment", "outfit"], skills: ["blender-clothing"] },
    { keywords: ["render", "rendering", "cycles", "eevee", "workbench"], skills: ["blender-rendering"] },
    { keywords: ["texture", "texturing"], skills: ["blender-texturing"] },
    { keywords: ["bake", "baking", "normal map", "ao", "curvature"], skills: ["blender-texture-baking"] },
    { keywords: ["sculpt", "sculpting", "remesh", "dyntopo", "multires"], skills: ["blender-sculpting"] },
    { keywords: ["geometry nodes", "geometry-nodes", "scatter", "procedural"], skills: ["blender-geometry-nodes"] },
    { keywords: ["hair", "fur", "groom", "beard", "eyebrow"], skills: ["blender-hair-grooming"] },
    { keywords: ["weather", "rain", "snow", "storm", "lightning", "fog"], skills: ["blender-weather-fx"] },
    { keywords: ["video", "sequencer", "motion tracking", "vfx"], skills: ["blender-video-editing"] },
    { keywords: ["npr", "toon", "cel", "anime", "cartoon", "outline"], skills: ["blender-stylized-npr"] },
    { keywords: ["pbr", "material", "bsdf", "orm", "albedo"], skills: ["blender-pbr-materials"] },
    { keywords: ["lighting", "lookdev", "hdri", "camera"], skills: ["blender-lighting-lookdev"] },
    { keywords: ["export", "glb", "gltf", "fbx", "usd", "roblox", "unity", "unreal"], skills: ["blender-export-pipelines"] },
    { keywords: ["retopology", "retopo", "uv", "unwrap", "udim"], skills: ["blender-retopology-uv"] },
    { keywords: ["scene", "collection", "asset library", "catalog"], skills: ["blender-scene-setup"] },
    { keywords: ["simulation", "physics", "rigid body", "mantaflow", "fluid"], skills: ["blender-simulation"] },
    { keywords: ["addon", "add-on", "extension", "manifest"], skills: ["blender-addon-development"] },
    { keywords: ["asset", "qa", "review gate", "z-fighting"], skills: ["blender-asset-qa"] },
    { keywords: ["environment", "terrain", "landscape", "biome", "dungeon"], skills: ["blender-environment-kits"] },
    { keywords: ["optimization", "lod", "decimation", "budget", "draw call"], skills: ["blender-game-optimization"] },
    { keywords: ["pipeline", "batch", "render farm", "ci"], skills: ["blender-pipeline-automation"] },
    { keywords: ["workflow", "recipe", "playbook"], skills: ["blender-workflow-recipes"] },
    { keywords: ["shapekey", "shape key", "facial", "arkit", "viseme"], skills: ["blender-facial-shapekeys"] },
    { keywords: ["hardsurface", "hard surface", "prop", "weapon", "vehicle"], skills: ["blender-hardsurface-modeling"] },
    { keywords: ["time of day", "sky", "sun", "dawn", "sunset", "night"], skills: ["blender-time-of-day"] },
    { keywords: ["core", "bpy", "blend"], skills: ["blender-core"] },
  ]
  const otherRules: Array<{ keywords: string[]; skills: string[] }> = [
    { keywords: ["craft anything", "craft-anything", "craft"], skills: ["craft-anything"] },
    { keywords: ["opencode"], skills: ["OpenCode"] },
    { keywords: ["playwright", "browser automation"], skills: ["playwright", "playwright-cli"] },
    { keywords: ["reverse engineer", "rea", "reverse-engineering"], skills: ["reverse-engineer-anything"] },
    { keywords: ["create skill", "skill creator", "skill-creator", "install skill", "skill installer", "skill-installer"], skills: ["skill-creator", "skill-installer"] },
    { keywords: ["spreadsheet", "xlsx", "csv", "excel"], skills: ["spreadsheet"] },
    { keywords: ["threejs", "three.js"], skills: ["threejs-fundamentals"] },
    { keywords: ["web design", "frontend", "ui component", "game ui", "design guidelines"], skills: ["web-design-guidelines", "design-taste-frontend", "game-ui-frontend"] },
    { keywords: ["writing", "prose", "writing guidelines", "writing-guidelines"], skills: ["writing-guidelines"] },
    { keywords: ["web game", "html game", "javascript game"], skills: ["develop-web-game"] },
    { keywords: ["playtest", "game playtest"], skills: ["game-playtest"] },
    { keywords: ["game ui", "game hud", "game menu"], skills: ["game-ui-frontend"] },
    { keywords: ["comfyui", "comfyui prompt", "stable diffusion", "flux", "sdxl", "wan"], skills: ["comfyui-prompt-engineer"] },
    { keywords: ["report issue", "opencode issue", "bug report"], skills: ["Report"] },
  ]

  const rules = isBlenderRequest(lower) ? [...blenderRules, ...otherRules] : otherRules
  for (const rule of rules) {
    if (rule.keywords.some((k) => hasKeyword(lower, k))) {
      for (const s of rule.skills) {
        if (skillIds.has(s)) mandatory.add(s)
      }
    }
  }

  mandatory.add("find-skills")
  if (Array.from(mandatory).some((id) => id.startsWith("blender-"))) {
    mandatory.add("blender-core")
  }
  return mandatory
}

function mandatoryNamespacesForRequest(userRequest: string, namespaces: NamespaceCandidate[]): Set<string> {
  const lower = userRequest.toLowerCase()
  const nsNames = new Set(namespaces.map((n) => n.name))
  const mandatory = new Set<string>()

  for (const n of namespaces) {
    if (hasKeyword(lower, n.name.toLowerCase())) mandatory.add(n.name)
  }

  const rules: Array<{ keywords: string[]; namespaces: string[] }> = [
    { keywords: ["context7"], namespaces: ["context7"] },
    { keywords: ["playwright"], namespaces: ["playwright-browser"] },
    { keywords: ["rea"], namespaces: ["rea"] },
    { keywords: ["sequential-thinking"], namespaces: ["sequential-thinking"] },
    { keywords: ["shadcn"], namespaces: ["shadcn"] },
    { keywords: ["automation"], namespaces: ["automation"] },
    { keywords: ["opencode"], namespaces: ["opencode"] },
    { keywords: ["blender"], namespaces: ["blender"] },
    { keywords: ["craft anything", "craft-anything", "craft"], namespaces: ["craft-anything"] },
    { keywords: ["godot"], namespaces: ["godot"] },
    { keywords: ["comfyui"], namespaces: ["comfyui"] },
    { keywords: ["superpowers"], namespaces: ["superpowers"] },
    { keywords: ["chrome devtools", "cdp"], namespaces: ["chrome-devtools"] },
  ]

  for (const rule of rules) {
    if (rule.keywords.some((k) => hasKeyword(lower, k))) {
      for (const n of rule.namespaces) {
        if (nsNames.has(n)) mandatory.add(n)
      }
    }
  }

  return mandatory
}

async function selectContext(
  userRequest: string,
  skills: SkillCandidate[],
  namespaces: NamespaceCandidate[]
): Promise<Selection | null> {
  const explicitSkills = new Set<string>()
  const explicitNamespaces = new Set<string>()
  const lower = userRequest.toLowerCase()
  for (const s of skills) {
    if (hasKeyword(lower, s.name.toLowerCase())) explicitSkills.add(s.id)
  }
  for (const n of namespaces) {
    if (hasKeyword(lower, n.name.toLowerCase())) explicitNamespaces.add(n.name)
  }
  explicitSkills.add("find-skills")

  const candidateSkills = selectCandidateSkills(userRequest, skills)
  const candidateNamespaces = selectCandidateNamespaces(userRequest, namespaces)
  const mandatorySkills = mandatorySkillsForRequest(userRequest, skills)
  const mandatoryNamespaces = mandatoryNamespacesForRequest(userRequest, namespaces)

  const stateLines = [
    "Task: select the minimal relevant skills and MCP namespaces for the latest user request.",
    `User request: ${userRequest}`,
    "Candidate skills (name: short description):",
    ...candidateSkills.map((s) => `- ${s.name}: ${s.description.slice(0, 80)}`),
    "Candidate MCP namespaces (name: short description):",
    ...candidateNamespaces.map((n) => `- ${n.name}: ${n.description.slice(0, 80)}`),
  ]
  const state = stateLines.join("\n")

  const questions: Record<string, any> = {}
  for (let i = 0; i < candidateSkills.length; i++) {
    questions[`skill_${i}`] = {
      type: "noul",
      instructions: `Is the skill "${candidateSkills[i].name}" relevant to the user's request?`,
    }
  }
  for (let i = 0; i < candidateNamespaces.length; i++) {
    questions[`namespace_${i}`] = {
      type: "noul",
      instructions: `Is the MCP namespace "${candidateNamespaces[i].name}" relevant to the user's request?`,
    }
  }

  if (isCircuitOpen()) {
    return null
  }

  const start = Date.now()
  try {
    const response = await callNemotron(state, questions)
    const latencyMs = Date.now() - start
    recordSuccess()
    const answers = response?.answers ?? {}

    const skillScores: Array<{ id: string; score: number }> = []
    for (let i = 0; i < candidateSkills.length; i++) {
      const ans = answers[`skill_${i}`]
      const score = typeof ans?.noul === "number" ? ans.noul : 0
      skillScores.push({ id: candidateSkills[i].id, score })
    }
    skillScores.sort((a, b) => b.score - a.score)
    const selectedSkills = new Set<string>(explicitSkills)
    for (const s of mandatorySkills) selectedSkills.add(s)
    for (const s of skillScores) {
      if (s.score >= 0.5 && selectedSkills.size < MAX_SELECTED_SKILLS) {
        selectedSkills.add(s.id)
      }
    }
    if (Array.from(selectedSkills).some((id) => id.startsWith("blender-"))) {
      selectedSkills.add("blender-core")
    }

    const namespaceScores: Array<{ name: string; score: number }> = []
    for (let i = 0; i < candidateNamespaces.length; i++) {
      const ans = answers[`namespace_${i}`]
      const score = typeof ans?.noul === "number" ? ans.noul : 0
      namespaceScores.push({ name: candidateNamespaces[i].name, score })
    }
    namespaceScores.sort((a, b) => b.score - a.score)
    const selectedNamespaces = new Set<string>(explicitNamespaces)
    for (const n of mandatoryNamespaces) selectedNamespaces.add(n)
    for (const n of namespaceScores) {
      if (n.score >= 0.5 && selectedNamespaces.size < MAX_SELECTED_NAMESPACES) {
        selectedNamespaces.add(n.name)
      }
    }

    return {
      skills: Array.from(selectedSkills),
      namespaces: Array.from(selectedNamespaces),
      source: "nemotron",
      latencyMs,
    }
  } catch (error) {
    recordFailure()
    console.error("decision-context Nemotron selection failed:", error)
    return null
  }
}

function filterContextText(
  text: string,
  selectedSkills: Set<string>,
  selectedNamespaces: Set<string>
): { text: string; metrics: Record<string, number> } {
  const originalSkillBlockMatch = text.match(/<available_skills>([\s\S]*?)<\/available_skills>/)
  const originalSkillBlock = originalSkillBlockMatch ? originalSkillBlockMatch[0] : ""
  const skills = extractSkills(text)
  const skillById = new Map(skills.map((s) => [s.id, s]))

  const selectedSkillBlocks: string[] = []
  for (const s of skills) {
    if (selectedSkills.has(s.id)) selectedSkillBlocks.push(s.block)
  }
  if (!selectedSkills.has("find-skills") && skillById.has("find-skills")) {
    selectedSkills.add("find-skills")
    selectedSkillBlocks.push(skillById.get("find-skills")!.block)
  }
  const uniqueSkillBlocks = Array.from(new Set(selectedSkillBlocks))
  const filteredSkillBlock = `<available_skills>\n${uniqueSkillBlocks.join("\n")}\n</available_skills>`
  const skillNote =
    "\nOnly skills relevant to the current task are listed. Use the skill tool with a skill name if you know it, or load find-skills to discover more.\n"
  let newText = text.replace(originalSkillBlock, filteredSkillBlock + skillNote)

  const nsStart = newText.indexOf("## Namespaces")
  const mcpStart = newText.indexOf("<mcp_instructions>")
  let originalNamespaceChars = 0
  let filteredNamespaceChars = 0
  if (nsStart !== -1 && mcpStart !== -1 && mcpStart > nsStart) {
    const section = newText.slice(nsStart, mcpStart)
    originalNamespaceChars = section.length
    const namespaces = extractNamespaces(newText)
    const introLines = [
      "## Namespaces",
      "",
      "A namespace is not a tool. Call `search({ namespace })` to find its tools.",
      "Filtered MCP namespaces for this task. Use search({ namespace }) to discover additional tools if needed.",
    ]
    const selectedBlocks: string[] = []
    for (const n of namespaces) {
      if (selectedNamespaces.has(n.name)) selectedBlocks.push(n.block)
    }
    const newSection = introLines.join("\n") + "\n" + selectedBlocks.join("\n") + "\n"
    filteredNamespaceChars = newSection.length
    newText = newText.slice(0, nsStart) + newSection + newText.slice(mcpStart)
  }

  const mcpMatch = newText.match(/<mcp_instructions>([\s\S]*?)<\/mcp_instructions>/)
  const originalMcpChars = mcpMatch ? mcpMatch[0].length : 0
  let filteredMcpChars = originalMcpChars
  if (mcpMatch) {
    const serverMap = extractMcpInstructions(newText)
    const keptServers: string[] = []
    for (const [name, block] of serverMap.entries()) {
      if (selectedNamespaces.has(name)) keptServers.push(block)
    }
    if (keptServers.length > 0) {
      const newMcpBlock = `<mcp_instructions>\n${keptServers.join("\n")}\n</mcp_instructions>`
      filteredMcpChars = newMcpBlock.length
      newText = newText.replace(mcpMatch[0], newMcpBlock)
    } else {
      filteredMcpChars = 0
      newText = newText.replace(mcpMatch[0], "")
    }
  }

  return {
    text: newText,
    metrics: {
      originalSkillChars: originalSkillBlock.length,
      filteredSkillChars: filteredSkillBlock.length + skillNote.length,
      originalNamespaceChars,
      filteredNamespaceChars,
      originalMcpChars,
      filteredMcpChars,
    },
  }
}

function safeJson(value: unknown): string {
  return JSON.stringify(value, (_key, val) => {
    if (typeof val === "string" && val.length > 200000) {
      return val.slice(0, 200000) + "...[truncated]"
    }
    return val
  })
}

export default Plugin.define({
  id: "decision-context",
  async setup(ctx) {
    const mode = String(ctx.options.mode ?? "log")
    const dump = Boolean(ctx.options.dump ?? false)

    ctx.session.hook("context", async (event) => {
      try {
        const systemParts = event.system ?? []
        const tools = event.tools ?? {}
        const toolNames = Object.keys(tools)
        const systemSummary = systemParts.map((part, index) => ({
          index,
          type: part.type,
          textLength: typeof part.text === "string" ? part.text.length : 0,
          metadataKeys: part.metadata ? Object.keys(part.metadata) : [],
        }))
        const toolSummary = toolNames.map((name) => {
          const def = tools[name]
          const description = typeof def?.description === "string" ? def.description : ""
          const inputJson = safeJson(def?.input ?? {})
          return {
            name,
            descriptionLength: description.length,
            inputSchemaLength: inputJson.length,
          }
        })
        const record = {
          timestamp: Date.now(),
          sessionID: event.sessionID,
          agent: event.agent,
          model: event.model,
          kind: event.kind,
          mode,
          systemPartCount: systemParts.length,
          systemTotalChars: systemSummary.reduce((sum, p) => sum + p.textLength, 0),
          systemSummary,
          toolCount: toolNames.length,
          toolSummary,
          messageCount: event.messages?.length ?? 0,
        }
        fs.appendFileSync(LOG_PATH, JSON.stringify(record) + "\n")

        if (mode === "filter") {
          const latestUserRaw = extractLatestUserText(event.messages ?? [])
          const latestUser = sanitizeUserRequest(latestUserRaw)
          const contextPartIndex = systemParts.findIndex(
            (part: any) =>
              typeof part.text === "string" &&
              (part.text.includes("<available_skills>") || part.text.includes("## Namespaces"))
          )
          const debugRecord = {
            timestamp: Date.now(),
            sessionID: event.sessionID,
            agent: event.agent,
            model: event.model,
            mode,
            messageCount: event.messages?.length ?? 0,
            latestUserRawLength: latestUserRaw.length,
            latestUserLength: latestUser.length,
            contextPartIndex,
            skillsCount: contextPartIndex !== -1 ? extractSkills(systemParts[contextPartIndex].text).length : 0,
            namespacesCount: contextPartIndex !== -1 ? extractNamespaces(systemParts[contextPartIndex].text).length : 0,
            namespaceNames: contextPartIndex !== -1 ? extractNamespaces(systemParts[contextPartIndex].text).map((n) => n.name) : [],
          }
          fs.appendFileSync("/tmp/opencode/opencode-context-debug.jsonl", JSON.stringify(debugRecord) + "\n")
          if (contextPartIndex !== -1 && latestUser.length > 0) {
            const contextPart = systemParts[contextPartIndex]
            const skills = extractSkills(contextPart.text)
            const namespaces = extractNamespaces(contextPart.text)
            const taskHash = hashText(latestUser)
            const cacheKey = `${event.sessionID}:${taskHash}`
            let selection = selectionCache.get(cacheKey)
            if (!selection) {
              selection = await selectContext(latestUser, skills, namespaces)
              if (selection) {
                selectionCache.set(cacheKey, selection)
                if (selectionCache.size > MAX_CACHE_ENTRIES) {
                  const firstKey = selectionCache.keys().next().value
                  if (firstKey) selectionCache.delete(firstKey)
                }
              }
            }
            if (selection) {
              const selectedSkills = new Set(selection.skills)
              const selectedNamespaces = new Set(selection.namespaces)
              const filtered = filterContextText(contextPart.text, selectedSkills, selectedNamespaces)
              contextPart.text = filtered.text
              const selectionRecord = {
                timestamp: Date.now(),
                sessionID: event.sessionID,
                agent: event.agent,
                model: event.model,
                taskHash,
                userRequestLength: latestUser.length,
                candidateSkills: skills.filter((s) => selectCandidateSkills(latestUser, skills).some((c) => c.id === s.id)).map((s) => s.id),
                candidateNamespaces: namespaces.filter((n) => selectCandidateNamespaces(latestUser, namespaces).some((c) => c.name === n.name)).map((n) => n.name),
                selectedSkills: Array.from(selectedSkills),
                selectedNamespaces: Array.from(selectedNamespaces),
                source: selection.source,
                latencyMs: selection.latencyMs ?? null,
                metrics: filtered.metrics,
              }
              fs.appendFileSync(SELECTION_LOG_PATH, JSON.stringify(selectionRecord) + "\n")
            }
          }
        }

        if (dump) {
          const dumpPath = `/tmp/opencode/opencode-context-dump-${event.sessionID}.json`
          fs.writeFileSync(
            dumpPath,
            JSON.stringify({
              sessionID: event.sessionID,
              agent: event.agent,
              model: event.model,
              kind: event.kind,
              system: systemParts,
              tools,
            }, null, 2),
            { mode: 0o600 }
          )
        }
      } catch (error) {
        // Never break the request because of logging/filtering failures.
        console.error("decision-context plugin error:", error)
      }
    })
  },
})
