import CoreML
import Foundation
let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let result = try MLModel.compileModel(at: directory.appending(path:"DinoGlobal.mlpackage"))
try FileManager.default.copyItem(at:result,to:directory.appending(path:"DinoGlobal.mlmodelc"))
