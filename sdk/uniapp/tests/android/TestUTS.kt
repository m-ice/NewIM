package uts.sdk.modules.newimSession

import android.content.Context

// The Gradle probe calls the generated native Kotlin entry using the actual app context.
object UTSAndroid {
    lateinit var context: Context
    fun getAppContext(): Context = context
}

// These generated JS entries are compiled here. A DCloud host exercises its real callback runtime.
class UTSCallback(private val callback: (Array<out String>) -> Unit) {
    var fnJS: Any? = null
    operator fun invoke(vararg values: String) = callback(values)
}
