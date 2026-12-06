//
//  SigningPipeline.swift
//  AltContainer integrated store
//
//  Retired in 9.7.0. The signing / install pipeline that
//  lived here (and the layers around it) was replaced by
//  AppInstaller.swift: one straight-line install flow
//  modeled on SideStore, used by every install / refresh
//  path. PreparedApp, SigningMethod and RefreshRegistry
//  moved there as well. This file intentionally contains
//  no code; it stays in the tree only because the release
//  push mechanism cannot delete remote files.
//
