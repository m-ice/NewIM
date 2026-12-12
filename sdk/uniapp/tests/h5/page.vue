<template><view>NewIM H5 检查</view></template>

<script setup lang="__LANG__">
import { openSession, invokeSession, closeSession, provideCredential, rejectCredential } from "../../uni_modules/newim-session"
import { expose } from "../../fixture.mjs"

expose(openSession, invokeSession, closeSession, provideCredential, rejectCredential)
</script>
