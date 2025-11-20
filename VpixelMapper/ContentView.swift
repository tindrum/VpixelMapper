// ContentView.swift
import SwiftUI
import RealityKit
import ARKit
import Combine

struct ContentView: View {
    @StateObject private var mapper = NeoPixelMapper()
    
    var body: some View {
        ZStack {
            ARViewContainer(mapper: mapper)
                .ignoresSafeArea()
            
            VStack {
                HStack {
                    Text("LED \(mapper.currentIndex)")
                        .font(.title2.bold())
                        .foregroundColor(.white)
                    Spacer()
                    Text("\(mapper.completedCount)/200")
                        .font(.title2.bold())
                        .foregroundColor(mapper.completedCount == 200 ? .green : .white)
                }
                .padding()
                .background(Color.black.opacity(0.6))
                
                Spacer()
                
                VStack(spacing: 20) {
                    Text(mapper.isRunning ? "Move around the tree slowly" : "Ready")
                        .font(.title3)
                        .foregroundColor(.white)
                    
                    HStack(spacing: 40) {
                        Button(mapper.isRunning ? "STOP" : "START MAPPING") {
                            mapper.toggleMapping()
                        }
                        .font(.title2.bold())
                        .frame(width: 160, height: 60)
                        .background(mapper.isRunning ? Color.red : Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(16)
                        
                        if !mapper.isRunning && mapper.completedCount == 200 {
                            Button("DOWNLOAD JSON") {
                                mapper.exportJSON()
                            }
                            .font(.title2.bold())
                            .frame(width: 160, height: 60)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(16)
                        }
                    }
                }
                .padding(.bottom, 50)
                .background(Color.black.opacity(0.4))
            }
        }
    }
}

class NeoPixelMapper: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isRunning = false
    @Published var currentIndex = 0
    @Published var completedCount = 0
    
    private var arView: ARView!
    private var samples: [[SIMD3<Float>]] = Array(repeating: [], count: 200)
    private let minSamplesPerLED = 4
    private var timer: Timer?
    
    private let espURL = "http://192.168.1.100"  // CHANGE TO YOUR ESP32 IP
    
    override init() {
        super.init()
    }
    
    func setup(in arView: ARView) {
        self.arView = arView
        
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .mesh
        config.frameSemantics = [.sceneDepth]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        arView.session.delegate = self
        arView.session.run(config)
    }
    
    func toggleMapping() {
        isRunning.toggle()
        if isRunning {
            samples = Array(repeating: [], count: 200)
            currentIndex = 0
            completedCount = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { _ in
                self.pulseCurrentLED()
                self.currentIndex = (self.currentIndex + 1) % 200
            }
        } else {
            timer?.invalidate()
            turnOffAll()
        }
    }
    
    private func pulseCurrentLED() {
        let url = URL(string: "\(espURL)/pulse?index=\(currentIndex)")!
        URLSession.shared.dataTask(with: url).resume()
    }
    
    private func turnOffAll() {
        let url = URL(string: "\(espURL)/off")!
        URLSession.shared.dataTask(with: url).resume()
    }
    
    // MARK: - ARSessionDelegate - This is where the magic happens
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isRunning else { return }
        
        guard let depth = frame.sceneDepth?.depthMap else { return }
        
        let pixelBuffer = frame.capturedImage
        let brightest = findBrightestPixel(in: pixelBuffer)
        if brightest.brightness < 0.9 { return }  // not bright enough
        
        let depthValue = depth.sampleDepth(at: brightest.point)
        if depthValue < 0.1 || depthValue > 6 { return }
        
        let normalized = CGPoint(x: brightest.point.x / CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
                                 y: brightest.point.y / CGFloat(CVPixelBufferGetHeight(pixelBuffer)))
        
        // Approximate world position from camera forward vector and depth
        let cameraTransform = frame.camera.transform
        let cameraPosition = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let forward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)
        let worldPos = cameraPosition + forward * depthValue
        
        let prevIndex = currentIndex == 0 ? 199 : currentIndex - 1
        samples[prevIndex].append(worldPos)
        
        DispatchQueue.main.async {
            self.completedCount = self.samples.filter { $0.count >= self.minSamplesPerLED }.count
        }
    }
    
    private func findBrightestPixel(in buffer: CVPixelBuffer) -> (point: CGPoint, brightness: Float) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let base = unsafeBitCast(CVPixelBufferGetBaseAddress(buffer), to: UnsafeMutablePointer<UInt8>.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        
        var maxBrightness: Float = 0
        var bestPoint = CGPoint.zero
        
        for y in stride(from: 0, to: height, by: 8) {
            for x in stride(from: 0, to: width, by: 8) {
                let offset = y * bytesPerRow + x * 4
                let r = Float(base[offset])
                let g = Float(base[offset+1])
                let b = Float(base[offset+2])
                let brightness = (r + g + b) / (3 * 255)
                if brightness > maxBrightness {
                    maxBrightness = brightness
                    bestPoint = CGPoint(x: x, y: y)
                }
            }
        }
        
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        return (bestPoint, maxBrightness)
    }
    
    func exportJSON() {
        var points: [String: Any] = [:]
        let rounding = Int(4)
        for (i, arr) in samples.enumerated() {
            if arr.count == 0 { continue }
            
            let zero = SIMD3<Float>(repeating: 0)
            let sum = arr.reduce(zero) { (acc, val) -> SIMD3<Float> in
                SIMD3<Float>(acc.x + val.x, acc.y + val.y, acc.z + val.z)
            }
            let count = Float(arr.count)
            let avg = SIMD3<Float>(sum.x / count, sum.y / count, sum.z / count)
            
            let pointX = avg.x
            let pointY = avg.y
            let pointZ = avg.z
            
            let averageX = Double(pointX.rounded(toPlaces: rounding))
            let averageY = Double(pointY.rounded(toPlaces: rounding))
            let averageZ = Double(pointZ.rounded(toPlaces: rounding))
            
            
            points["\(i)"] = [
                "x": averageX,
                "y": averageY,
                "z": averageZ,
                "samples": arr.count
            ]
        }
        
        let json = ["points": points]
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted),
              let docDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        
        let fileURL = docDir.appendingPathComponent("neopixel_pointcloud.json")
        try? data.write(to: fileURL)
        
        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
           let window = windowScene.keyWindow,
           let rootVC = window.rootViewController {
            rootVC.present(activity, animated: true)
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    let mapper: NeoPixelMapper
    
    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero)
        mapper.setup(in: view)
        return view
    }
    
    func updateUIView(_ uiView: ARView, context: Context) {}
}

extension Float {
    func rounded(toPlaces places: Int) -> Double {
        let multiplier = pow(10.0, Double(places))
        return (Double(self) * multiplier).rounded() / multiplier
    }
}

extension SIMD3 where Scalar == Float {
    static func + (lhs: SIMD3<Float>, rhs: SIMD3<Float>) -> SIMD3<Float> {
        return SIMD3(lhs.x + rhs.x, lhs.y + rhs.y, lhs.z + rhs.z)
    }
}

extension CVPixelBuffer {
    func sampleDepth(at point: CGPoint) -> Float {
        CVPixelBufferLockBaseAddress(self, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(self, .readOnly) }
        let width = CVPixelBufferGetWidth(self)
        let height = CVPixelBufferGetHeight(self)
        let x = max(0, min(Int(point.x), width - 1))
        let y = max(0, min(Int(point.y), height - 1))
        let rowBytes = CVPixelBufferGetBytesPerRow(self)
        let base = CVPixelBufferGetBaseAddress(self)!.assumingMemoryBound(to: UInt8.self)
        let offset = y * rowBytes + x * MemoryLayout<Float32>.size
        let depth = base.withMemoryRebound(to: Float32.self, capacity: 1) { ptr in
            return ptr.advanced(by: offset / MemoryLayout<Float32>.size).pointee
        }
        return depth
    }
}
