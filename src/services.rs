use objc2::AnyThread;
use objc2_core_graphics::CGImage;
use objc2_foundation::{NSArray, NSDictionary, NSString};
use objc2_service_management::{SMAppService, SMAppServiceStatus};
use objc2_vision::{
    VNImageRequestHandler, VNRecognizeTextRequest, VNRequest, VNRequestTextRecognitionLevel,
};

#[unsafe(no_mangle)]
extern "C" fn pasta_login_enabled() -> bool {
    unsafe { SMAppService::mainAppService().status() == SMAppServiceStatus::Enabled }
}
#[unsafe(no_mangle)]
extern "C" fn pasta_login_set(enabled: bool) {
    unsafe {
        let service = SMAppService::mainAppService();
        let result = if enabled {
            if service.status() == SMAppServiceStatus::Enabled {
                return;
            }
            service.registerAndReturnError()
        } else {
            service.unregisterAndReturnError()
        };
        if let Err(e) = result {
            eprintln!("Pasta: 设置开机自启失败 {e:?}");
        }
    }
}

#[unsafe(no_mangle)]
extern "C" fn pasta_ocr(image: &CGImage, len: &mut usize) -> *mut u8 {
    let req = VNRecognizeTextRequest::new();
    req.setRecognitionLanguages(&NSArray::from_retained_slice(&[
        NSString::from_str("zh-Hans"),
        NSString::from_str("en-US"),
    ]));
    req.setRecognitionLevel(VNRequestTextRecognitionLevel::Accurate);
    req.setUsesLanguageCorrection(true);
    let handler = unsafe {
        VNImageRequestHandler::initWithCGImage_options(
            VNImageRequestHandler::alloc(),
            image,
            &NSDictionary::new(),
        )
    };
    let requests = NSArray::<VNRequest>::from_slice(&[&req]);
    if handler.performRequests_error(&requests).is_err() {
        return std::ptr::null_mut();
    }
    let Some(observations) = req.results() else {
        return std::ptr::null_mut();
    };
    let lines: Vec<String> = observations
        .iter()
        .filter_map(|o| {
            o.topCandidates(1)
                .firstObject()
                .map(|t| t.string().to_string())
        })
        .collect();
    let text = lines.join("\n").into_bytes();
    *len = text.len();
    if text.is_empty() {
        std::ptr::null_mut()
    } else {
        Box::into_raw(text.into_boxed_slice()).cast::<u8>()
    }
}
