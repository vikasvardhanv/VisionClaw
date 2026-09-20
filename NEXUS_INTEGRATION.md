# JARVIS + VisionClaw Integration

## Setup

1. Update Xcode project settings:
   - Copy `NexusConfig.swift` to your project
   - Update bundle identifier if needed

2. Add network requests to main ViewController:

```swift
import Foundation

class NexusIntegration {
    func sendCameraFrame(_ imageData: Data) async {
        let url = URL(string: NexusConfig.VISION_ENDPOINT)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let imageB64 = imageData.base64EncodedString()
        let payload = ["image_base64": imageB64]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        
        let (data, _) = try await URLSession.shared.data(for: request)
        let response = try JSONDecoder().decode([String: Any].self, from: data)
        print("Vision result: \(response)")
    }
    
    func sendPrompt(_ text: String, visionContext: String) async {
        let url = URL(string: NexusConfig.CONVERSE_ENDPOINT)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let payload = ["prompt": text, "vision_context": visionContext]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        
        let (data, _) = try await URLSession.shared.data(for: request)
        print("LLM response: \(data)")
    }
}
```

3. Build and run in Xcode:
   ```bash
   open samples/CameraAccess/CameraAccess.xcodeproj
   ```

## Models

- **Vision**: YOLO11n (7ms object detection)
- **LLM**: Qwen2.5-7B (120ms reasoning)  
- **TTS**: Qwen3-TTS (60ms voice synthesis)
- **Total**: ~200ms end-to-end

## API Endpoints

### POST /v1/health
Health check. Returns service status.

### POST /v1/vision
Send camera frame, get object detection + scene description.

Request:
```json
{
  "image_base64": "..."
}
```

Response:
```json
{
  "status": "ok",
  "objects_detected": ["person", "phone"],
  "scene": "...",
  "latency_ms": 45
}
```

### POST /v1/converse
Send user prompt + vision context, get LLM response.

Request:
```json
{
  "prompt": "What is this?",
  "vision_context": "person at desk"
}
```

Response:
```json
{
  "status": "ok",
  "response": "...",
  "latency_ms": 120
}
```

