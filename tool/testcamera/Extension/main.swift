import CoreMediaIO
import Foundation

let providerSource = ProviderSource(queue: DispatchQueue(label: "cc.lxy.meteor.testcamera.extension"))
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
