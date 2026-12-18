import AppKit
import Foundation
import ModelIO
import SceneKit
import SceneKit.ModelIO

struct Loaded3DSceneResult: @unchecked Sendable {
    let scene: SCNScene
    let modelContainer: SCNNode
    let initialCameraPosition: SCNVector3
    let meshNodeCount: Int
    let vertexEstimate: Int
    let boundingRadius: CGFloat
    let animationPlayers: [SCNAnimationPlayer]
    let maxAnimationDuration: Double

    var hasAnimations: Bool { !animationPlayers.isEmpty && maxAnimationDuration > 0.01 }
}

enum Lightbox3DSceneLoader {
    /// Cached procedural 16-bit HDR Studio Softbox Equirectangular IBL Environment Map for physically-based materials.
    private static let studioIBLEnvironmentImage: CGImage? = generateProceduralHDRStudioIBL(width: 256, height: 128)

    /// Safely loads supported 3D assets off the main thread via `GlbModelLoader` (`.glb`/`.gltf`),
    /// ModelIO (`MDLAsset` → `SCNScene`), or native SceneKit, with automatic centering,
    /// procedural HDR Studio PBR IBL environment lighting, three-point soft studio rig,
    /// and skeletal/keyframe animation discovery.
    static func loadScene(from url: URL) -> Loaded3DSceneResult? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard LightboxMediaKind.isInteractiveModel3DExt(ext) else { return nil }

        var rawScene: SCNScene? = nil

        if LightboxMediaKind.isGlbModel3DExt(ext) {
            rawScene = GlbModelLoader.load(from: url)?.scene
        } else {
            if ext == "scn" || ext == "dae" {
                rawScene = try? SCNScene(url: url, options: [
                    .checkConsistency: false,
                    .flattenScene: false,
                ])
            }

            if rawScene == nil {
                if MDLAsset.canImportFileExtension(ext) || ext == "obj" || ext == "stl" || ext == "usdz" || ext == "usdc" || ext == "usda" || ext == "ply" || ext == "abc" {
                    let asset = MDLAsset(url: url)
                    asset.loadTextures()
                    if asset.count > 0 {
                        rawScene = SCNScene(mdlAsset: asset)
                    }
                }
            }

            if rawScene == nil {
                rawScene = try? SCNScene(url: url, options: [.checkConsistency: false])
            }
        }

        guard let importedScene = rawScene else { return nil }

        var meshCount = 0
        var vertexCount = 0
        var collectedPlayers: [SCNAnimationPlayer] = []
        var maxAnimDur: Double = 0

        importedScene.rootNode.enumerateChildNodes { node, _ in
            if let geom = node.geometry {
                meshCount += 1
                if let vSrc = geom.sources(for: .vertex).first {
                    vertexCount += vSrc.vectorCount
                }
                applyStudioFallbackMaterialIfNeeded(to: geom, ext: ext)
            }
            for key in node.animationKeys {
                if let player = node.animationPlayer(forKey: key) {
                    collectedPlayers.append(player)
                    let dur = player.animation.duration
                    if dur.isFinite && dur > maxAnimDur {
                        maxAnimDur = dur
                    }
                }
            }
        }
        guard meshCount > 0 else { return nil }

        let scene = SCNScene()
        scene.background.contents = NSColor(red: 0.085, green: 0.09, blue: 0.105, alpha: 1.0)

        // Procedural HDR Studio PBR IBL environment reflections for metallic/glossy surfaces
        if let ibl = studioIBLEnvironmentImage {
            scene.lightingEnvironment.contents = ibl
            scene.lightingEnvironment.intensity = 1.15
        }

        let pivotContainer = SCNNode()
        pivotContainer.name = "trove_model_container"
        let innerHolder = SCNNode()
        for child in importedScene.rootNode.childNodes {
            child.removeFromParentNode()
            innerHolder.addChildNode(child)
        }

        let (minV, maxV) = innerHolder.boundingBox
        let cx = (minV.x + maxV.x) * 0.5
        let cy = (minV.y + maxV.y) * 0.5
        let cz = (minV.z + maxV.z) * 0.5
        let dx = maxV.x - minV.x
        let dy = maxV.y - minV.y
        let dz = maxV.z - minV.z
        let radius = max(0.05, sqrt(dx * dx + dy * dy + dz * dz) * 0.5)

        innerHolder.position = SCNVector3(-cx, -cy, -cz)
        pivotContainer.addChildNode(innerHolder)
        scene.rootNode.addChildNode(pivotContainer)

        // Three-point studio soft lighting + subtle ambient fill complementing HDR IBL
        let keyLightNode = SCNNode()
        keyLightNode.light = SCNLight()
        keyLightNode.light?.type = .directional
        keyLightNode.light?.intensity = 900
        keyLightNode.light?.color = NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.94, alpha: 1.0)
        keyLightNode.position = SCNVector3(radius * 2.2, radius * 2.4, radius * 2.6)
        keyLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(keyLightNode)

        let fillLightNode = SCNNode()
        fillLightNode.light = SCNLight()
        fillLightNode.light?.type = .directional
        fillLightNode.light?.intensity = 420
        fillLightNode.light?.color = NSColor(calibratedRed: 0.84, green: 0.91, blue: 1.0, alpha: 1.0)
        fillLightNode.position = SCNVector3(-radius * 2.4, radius * 0.9, radius * 1.8)
        fillLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(fillLightNode)

        let rimLightNode = SCNNode()
        rimLightNode.light = SCNLight()
        rimLightNode.light?.type = .directional
        rimLightNode.light?.intensity = 560
        rimLightNode.light?.color = NSColor(calibratedRed: 0.92, green: 0.95, blue: 1.0, alpha: 1.0)
        rimLightNode.position = SCNVector3(0, radius * 1.8, -radius * 2.6)
        rimLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(rimLightNode)

        let ambientNode = SCNNode()
        ambientNode.light = SCNLight()
        ambientNode.light?.type = .ambient
        ambientNode.light?.intensity = 180
        ambientNode.light?.color = NSColor(white: 0.78, alpha: 1.0)
        scene.rootNode.addChildNode(ambientNode)

        // Framed Studio Camera
        let cameraNode = SCNNode()
        cameraNode.name = "trove_studio_camera"
        let cam = SCNCamera()
        cam.fieldOfView = 42
        cam.zNear = max(0.001, Double(radius) * 0.01)
        cam.zFar = max(1000.0, Double(radius) * 50.0)
        cam.automaticallyAdjustsZRange = true
        cam.wantsHDR = true
        cam.exposureOffset = 0.0
        cameraNode.camera = cam
        let camPos = SCNVector3(0, radius * 0.35, radius * 2.75)
        cameraNode.position = camPos
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)

        return Loaded3DSceneResult(
            scene: scene,
            modelContainer: pivotContainer,
            initialCameraPosition: camPos,
            meshNodeCount: meshCount,
            vertexEstimate: vertexCount,
            boundingRadius: radius,
            animationPlayers: collectedPlayers,
            maxAnimationDuration: maxAnimDur
        )
    }

    /// Generates an equirectangular 16-bit half-float Extended Linear Display P3 HDR Studio Softbox IBL map.
    private static func generateProceduralHDRStudioIBL(width: Int, height: Int) -> CGImage? {
        let count = width * height * 4
        var halfPixels = [UInt16](repeating: 0, count: count)

        @inline(__always)
        func toHalf(_ f: Float) -> UInt16 {
            TroveFloat16.toBits(max(0.0, min(65000.0, f)))
        }

        let oneHalf = toHalf(1.0)

        for y in 0..<height {
            // Equirectangular latitude: v = 0 (zenith, +Y), v = 1 (nadir, -Y)
            let v = (Float(y) + 0.5) / Float(height)
            let elev = (0.5 - v) * Float.pi // +pi/2 .. -pi/2

            for x in 0..<width {
                let u = (Float(x) + 0.5) / Float(width)
                let azim = (u - 0.5) * 2.0 * Float.pi // -pi .. +pi

                // Base studio dome gradient (cool charcoal floor -> soft neutral horizon -> bright ceiling)
                let skyT = max(0.0, min(1.0, elev / (Float.pi * 0.5) * 0.5 + 0.5))
                var r: Float = 0.08 + 0.24 * pow(skyT, 1.5)
                var g: Float = 0.085 + 0.25 * pow(skyT, 1.5)
                var b: Float = 0.10 + 0.28 * pow(skyT, 1.5)

                // Overhead rectangular HDR softbox (zenith key light, luminance ~3.2)
                if elev > 0.72 {
                    let soft = min(1.0, (elev - 0.72) / 0.22)
                    let box = soft * soft * 2.8
                    r += box * 1.02
                    g += box * 0.99
                    b += box * 0.94
                }

                // Warm right-side studio strip softbox
                let dWarmAz = abs(azim - 0.85)
                let dWarmEl = abs(elev - 0.22)
                if dWarmAz < 0.42 && dWarmEl < 0.35 {
                    let fx = 1.0 - (dWarmAz / 0.42)
                    let fy = 1.0 - (dWarmEl / 0.35)
                    let strip = fx * fx * fy * fy * 2.6
                    r += strip * 1.08
                    g += strip * 0.96
                    b += strip * 0.82
                }

                // Cool left-side fill reflector
                let dCoolAz = abs(azim + 1.15)
                let dCoolEl = abs(elev - 0.15)
                if dCoolAz < 0.50 && dCoolEl < 0.38 {
                    let fx = 1.0 - (dCoolAz / 0.50)
                    let fy = 1.0 - (dCoolEl / 0.38)
                    let fill = fx * fx * fy * fy * 1.8
                    r += fill * 0.78
                    g += fill * 0.92
                    b += fill * 1.12
                }

                // Subtle back rim accent strip
                let dRimAz = min(abs(azim - Float.pi), abs(azim + Float.pi))
                let dRimEl = abs(elev - 0.35)
                if dRimAz < 0.55 && dRimEl < 0.24 {
                    let fx = 1.0 - (dRimAz / 0.55)
                    let fy = 1.0 - (dRimEl / 0.24)
                    let rim = fx * fy * 2.1
                    r += rim * 0.95
                    g += rim * 0.98
                    b += rim * 1.05
                }

                let idx = (y * width + x) * 4
                halfPixels[idx] = toHalf(r)
                halfPixels[idx + 1] = toHalf(g)
                halfPixels[idx + 2] = toHalf(b)
                halfPixels[idx + 3] = oneHalf
            }
        }

        let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let data = halfPixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func applyStudioFallbackMaterialIfNeeded(to geometry: SCNGeometry, ext: String) {
        if geometry.materials.isEmpty {
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1.0)
            mat.roughness.contents = 0.42
            mat.metalness.contents = 0.08
            geometry.materials = [mat]
            return
        }
        if ext == "stl" || ext == "ply" {
            for mat in geometry.materials where mat.diffuse.contents == nil {
                mat.lightingModel = .physicallyBased
                mat.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1.0)
                mat.roughness.contents = 0.42
            }
        }
    }
}
