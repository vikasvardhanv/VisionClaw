//
// NexusConfig.swift
// VisionClaw + EDITH Integration
//

import Foundation

struct NexusConfig {
    static let NEXUS_API_HOST = "100.114.48.60"
    static let NEXUS_API_PORT = 9090
    static let NEXUS_API_BASE_URL = "http://\(NEXUS_API_HOST):\(NEXUS_API_PORT)/v1"
    
    // Endpoints
    static let VISION_ENDPOINT = "\(NEXUS_API_BASE_URL)/vision"
    static let CONVERSE_ENDPOINT = "\(NEXUS_API_BASE_URL)/converse"
    static let HEALTH_ENDPOINT = "\(NEXUS_API_BASE_URL)/health"
    
    // Models
    static let VISION_MODEL = "YOLO11n"      // Real-time object detection
    static let LLM_MODEL = "Qwen2.5-7B"      // Local reasoning
    static let TTS_MODEL = "Qwen3-TTS"       // Voice output
    
    // Timeouts
    static let VISION_TIMEOUT = 2.0          // ms
    static let LLM_TIMEOUT = 5.0             // ms
    static let TTS_TIMEOUT = 1.5             // ms
}
