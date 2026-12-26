import XCTest
@testable import 拾景

@MainActor
final class ImageStoreTests: XCTestCase {
    private var testMacIDs: [String] = []

    override func tearDown() async throws {
        for id in testMacIDs {
            ImageStore.shared.clear(macID: id)
        }
        await ImageStore.shared.waitForClear()
        testMacIDs.removeAll()
    }

    private func freshMacID() -> String {
        let id = "test-mac-" + UUID().uuidString
        testMacIDs.append(id)
        return id
    }

    func testDiskCacheWriteReadKeepOnlyAndUsage() {
        let macID = freshMacID()
        let imgA = TestFixtures.makeSolidPNG(width: 24, height: 16, color: .systemBlue)
        let imgB = TestFixtures.makeSolidPNG(width: 24, height: 16, color: .systemGreen)

        ImageStore.writeDisk(macID, "a.jpg", .thumb, imgA)
        ImageStore.writeDisk(macID, "a.jpg", .image, imgA)
        ImageStore.writeDisk(macID, "a.jpg", .original, imgA)
        ImageStore.writeDisk(macID, "b.jpg", .thumb, imgB)
        ImageStore.writeDisk(macID, "b.jpg", .hero, imgB)

        XCTAssertTrue(ImageStore.onDisk(macID, "a.jpg", .thumb))
        XCTAssertEqual(ImageStore.readDisk(macID, "a.jpg", .image), imgA)
        XCTAssertNotNil(ImageStore.cachedOriginal(macID: macID, name: "a.jpg"))
        XCTAssertNil(ImageStore.cachedOriginal(macID: macID, name: "b.jpg"))

        let usage = ImageStore.usage(macID: macID, names: ["a.jpg", "b.jpg"], cachedOtherBytes: 0)
        XCTAssertEqual(usage.data(.thumb).count, 2)
        XCTAssertEqual(usage.data(.thumb).inBatch, 2)
        XCTAssertEqual(usage.data(.hero).inBatch, 1)
        XCTAssertEqual(usage.data(.original).inBatch, 1)
        XCTAssertEqual(usage.viewable, 1, "仅 a.jpg 有大图或原图")
        XCTAssertEqual(usage.used, Int64(imgA.count * 3 + imgB.count * 2))

        // 换一批只保留 a.jpg：b.jpg 的缓存全部清理，a.jpg 保留
        ImageStore.keepOnly(macID: macID, names: ["a.jpg"])
        XCTAssertTrue(ImageStore.onDisk(macID, "a.jpg", .thumb))
        XCTAssertTrue(ImageStore.onDisk(macID, "a.jpg", .original))
        XCTAssertFalse(ImageStore.onDisk(macID, "b.jpg", .thumb))
        XCTAssertFalse(ImageStore.onDisk(macID, "b.jpg", .hero))
    }

    func testStopPrefetchTaskAndClearResetState() async {
        let macID = freshMacID()
        let data = TestFixtures.makeSolidPNG()
        ImageStore.writeDisk(macID, "only.jpg", .thumb, data)
        XCTAssertTrue(ImageStore.onDisk(macID, "only.jpg", .thumb))

        ImageStore.shared.pausePrefetch()
        XCTAssertFalse(ImageStore.shared.prefetching)
        XCTAssertTrue(ImageStore.shared.prefetchPaused)

        ImageStore.shared.clear(macID: macID)
        await ImageStore.shared.waitForClear()
        XCTAssertFalse(ImageStore.shared.prefetchPaused)
        XCTAssertNil(ImageStore.shared.prefetchDeferReason)
        XCTAssertFalse(ImageStore.onDisk(macID, "only.jpg", .thumb))
    }

    func testPrefetchDeferredUnderConstrainedNetworkAndLowPower() async {
        let mac = TestFixtures.makeMac()
        let session = RemoteSession(mac: mac, store: MacStore())
        session.walls = [TestFixtures.makeWall("a.jpg")]
        session.wallsRev = "rev-1"
        session.constrainedNetwork = true

        ImageStore.shared.cancelPrefetch()
        ImageStore.shared.prefetch(session, force: false)
        XCTAssertFalse(ImageStore.shared.prefetching)
        XCTAssertEqual(ImageStore.shared.prefetchDeferReason, .lowData)

        // 切入低电量时更新暂缓原因为 .lowPower；关闭低电量但仍处于低数据模式时应回落为 .lowData
        ImageStore.shared.handlePowerStateChange(isLowPower: true)
        XCTAssertEqual(ImageStore.shared.prefetchDeferReason, .lowPower)

        ImageStore.shared.handlePowerStateChange(isLowPower: false)
        XCTAssertEqual(ImageStore.shared.prefetchDeferReason, .lowData)

        // 切入高温状态时更新为 .thermal；降温且退出低数据模式后清空暂缓原因
        ImageStore.shared.handleThermalStateChange(isHighThermal: true)
        XCTAssertEqual(ImageStore.shared.prefetchDeferReason, .thermal)

        session.constrainedNetwork = false
        ImageStore.shared.handleThermalStateChange(isHighThermal: false)
        XCTAssertNil(ImageStore.shared.prefetchDeferReason)

        ImageStore.shared.handleConstrainedNetworkChange(true, for: session)
        XCTAssertEqual(ImageStore.shared.prefetchDeferReason, .lowData)

        ImageStore.shared.pausePrefetch()
        XCTAssertNil(ImageStore.shared.prefetchDeferReason)
        XCTAssertTrue(ImageStore.shared.prefetchPaused)

        ImageStore.shared.clear(macID: mac.id.uuidString)
        await ImageStore.shared.waitForClear()
        XCTAssertFalse(ImageStore.shared.prefetchPaused)
        XCTAssertNil(ImageStore.shared.prefetchDeferReason)
    }

    func testBlurredBackdropProducesValidImage() {
        let data = TestFixtures.makeSolidPNG(width: 80, height: 50, color: .systemPurple)
        guard let src = UIImage(data: data) else {
            return XCTFail("无法构造测试 UIImage")
        }
        let blurred = ImageStore.blurredBackdrop(from: src)
        XCTAssertNotNil(blurred)
        XCTAssertGreaterThan(blurred?.size.width ?? 0, 0)
        XCTAssertGreaterThan(blurred?.size.height ?? 0, 0)
    }

    private static func makePixelPNG(width: Int, height: Int, color: UIColor) -> Data {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: fmt)
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }.pngData() ?? Data()
    }

    func testDownsampleDiskFileAndDataCapsLargeImagesWithoutUpscaling() async {
        let macID = freshMacID()
        let bigData = Self.makePixelPNG(width: 1600, height: 900, color: .systemTeal)
        let smallData = Self.makePixelPNG(width: 120, height: 80, color: .systemOrange)

        ImageStore.writeDisk(macID, "big.jpg", .image, bigData)
        ImageStore.writeDisk(macID, "small.jpg", .image, smallData)

        guard let bigURL = ImageStore.diskFile(macID, "big.jpg", .image),
              let smallURL = ImageStore.diskFile(macID, "small.jpg", .image) else {
            return XCTFail("无法定位磁盘缓存文件路径")
        }

        // 磁盘直解按 maxPixel 下采样
        let downDisk = ImageStore.decodeDiskFile(bigURL, maxPixel: 800)
        XCTAssertNotNil(downDisk)
        XCTAssertEqual(Int(downDisk?.size.width ?? 0), 800)
        XCTAssertEqual(Int(downDisk?.size.height ?? 0), 450)

        // 小图不应被放大
        let keepSmall = ImageStore.decodeDiskFile(smallURL, maxPixel: 800)
        XCTAssertNotNil(keepSmall)
        XCTAssertEqual(Int(keepSmall?.size.width ?? 0), 120)
        XCTAssertEqual(Int(keepSmall?.size.height ?? 0), 80)

        // 内存 Data 下采样解码同样按上限裁剪
        let downData = ImageStore.decode(bigData, maxPixel: 600)
        XCTAssertNotNil(downData)
        XCTAssertEqual(Int(downData?.size.width ?? 0), 600)
        XCTAssertEqual(Int(downData?.size.height ?? 0), 338)

        // 离线 load 直接命中磁盘文件解码且不触发网络请求
        let mac = TestFixtures.makeMac(id: UUID(uuidString: macID) ?? UUID())
        let session = RemoteSession(mac: mac, store: MacStore())
        session.connection = .offline("离线测试")
        let sessionMacID = mac.id.uuidString
        testMacIDs.append(sessionMacID)
        ImageStore.writeDisk(sessionMacID, "offline.jpg", .image, bigData)
        let loaded = await ImageStore.shared.load(session, "offline.jpg", .image)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(ImageStore.shared.cached(session, "offline.jpg", .image))

        // 指定更高 maxPixel 时，按新档位独立解码并缓存，支持折叠屏展开与双指放大升级清晰度
        let outer = await ImageStore.shared.load(session, "offline.jpg", .image, maxPixel: 800)
        let inner = await ImageStore.shared.load(session, "offline.jpg", .image, maxPixel: 1600)
        XCTAssertEqual(Int(outer?.size.width ?? 0), 800)
        XCTAssertEqual(Int(inner?.size.width ?? 0), 1600)
        XCTAssertNotNil(ImageStore.shared.cached(session, "offline.jpg", .image, maxPixel: 800))
        XCTAssertNotNil(ImageStore.shared.cached(session, "offline.jpg", .image, maxPixel: 1600))
    }
}
